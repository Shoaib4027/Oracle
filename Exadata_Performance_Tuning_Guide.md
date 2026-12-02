# Oracle Exadata Performance Tuning Guide

Last updated: 2 Dec 2026

## Contents

- [Purpose and how to use this guide](#purpose-and-how-to-use-this-guide)
- [How to read an execution plan](#how-to-read-an-execution-plan)
- [Join methods explained](#join-methods-explained)
- [Exadata specifics](#exadata-specifics)
- [Parallel execution](#parallel-execution)
- [Statistics and cardinality](#statistics-and-cardinality)
- [Join tuning hints cheat sheet](#join-tuning-hints-cheat-sheet)
- [Case study: API_LOG_26Q4 vs API_LOG_26Q3](#case-study-api_log_26q4-vs-api_log_26q3)
- [Case study: API_LOG and BACKEND_LOG monitoring queries (primary vs Active Data Guard)](#case-study-api_log-and-backend_log-monitoring-queries-primary-vs-active-data-guard)
- [Tuning workflow and diagnostic scripts](#tuning-workflow-and-diagnostic-scripts)
- [Plan analysis log](#plan-analysis-log)

## Purpose and how to use this guide

Most slow queries on Exadata come from one root cause: the optimizer's row estimates are wrong, so it picks the wrong join order, join method or parallel distribution. This guide explains how to spot that in a plan and how to fix it, on Oracle 19c Exadata (ARCHNPR / ARCHPDB, and MIBPRCDB primary / MIBDRCDB Active Data Guard standby).

Read the sections in order the first time. After that, use the workflow checklist and the hint cheat sheet as references.

For each query to be analysed, collect these four things. Each case is recorded in the Plan analysis log at the end.

1. The SQL text, exactly as run.
2. The SQL Monitor report, as text or active HTML (script in the workflow section). This is the most useful one, because it shows actual rows, memory, temp and I/O per plan line.
3. The plan with runtime statistics from `dbms_xplan.display_cursor(..., 'ALLSTATS LAST +PREDICATE +OUTLINE')`.
4. Table, partition and index statistics for the tables involved: `num_rows`, `last_analyzed` and `stale_stats`.

## How to read an execution plan

A plan is a tree. Each line is an operation that consumes rows from the lines indented under it (its children) and passes rows up to its parent.

**Execution order rules**

1. Start at the top and go down to the first line that has no children. That line runs first.
2. A parent runs after its children have produced rows.
3. For a join with two children, the **first child** (upper line) is the driving / build input. The **second child** (lower line) is the probed / inner input.
4. `Id` numbers are not execution order. They are the tree's print order.

**Example from the API_LOG case**

```
 5  HASH JOIN SEMI                 <- join: child 1 = build, child 2 = probe
 6   JOIN FILTER CREATE :BF0000    <- build side also creates the bloom filter
10    TABLE ACCESS STORAGE FULL API_LOG_26Q4   <- BUILD input (runs first)
13   JOIN FILTER USE :BF0000       <- bloom filter applied on the probe side
15    TABLE ACCESS STORAGE FULL API_LOG_26Q3   <- PROBE input
```

**The single most important check: estimated rows vs actual rows**

Compare `E-Rows` (estimate) with `A-Rows` (actual) on every line. In SQL Monitor these are the *Estimated Rows* and *Actual Rows* columns. A difference of 10x or more means the optimizer was working from wrong information. Every decision above that line (join order, join method, distribution, memory) may then be wrong. Find the lowest line in the tree where the gap starts. That is where to fix it.

In `ALLSTATS LAST` output, `A-Rows` is the total over all executions (`Starts`), while `E-Rows` is per execution. On a nested loops inner side, compare `E-Rows x Starts` with `A-Rows`.

**SQL Monitor columns and what they tell you**

| Column | Meaning | What to look for |
| --- | --- | --- |
| Timeline | When the line was active during the run | Lines that run for the whole duration |
| Executions | How many times the line ran (per PX server for parallel lines) | High counts on nested loops inner side |
| Estimated Rows | Optimizer's row estimate | Compare with Actual Rows |
| Actual Rows | Rows really produced | 10x+ gap from estimate = stats problem |
| Memory | PGA used by hash / sort work areas | Peak memory of a join or sort |
| Temp | Spill to TEMP tablespace | Any large value on a join or sort = wrong build side or too little PGA |
| IO Requests / IO Bytes | Physical reads and writes | Where the I/O is spent; temp I/O shows up here too |
| Cell Offload Efficiency | Share of bytes filtered on storage cells | Low value on a big full scan = smart scan not effective |
| Activity % | Share of ASH samples on this line | The line where time is spent, and on which wait events |

**Predicate section**

Always read the predicates under the plan:

- `access(...)` means the predicate drives an index lookup or join.
- `filter(...)` means rows are read first and then discarded.
- `storage(...)` means Exadata applies the filter on the storage cells (smart scan).
- `SYS_OP_BLOOM_FILTER(:BF0000, ...)` means a bloom filter is applied.

## Join methods explained

Oracle has three join methods: nested loops, hash join and sort merge join. Each can run as an inner, outer, semi or anti join. The right choice depends almost entirely on how many rows each side returns, which is why accurate row estimates matter so much.

| Method | Best when | Cost grows with | Plan keyword |
| --- | --- | --- | --- |
| Nested loops | Few driving rows (hundreds to low thousands) and an index on the inner join column | Driving rows x cost of one inner lookup | `NESTED LOOPS` |
| Hash join | Large row counts on both sides, equality join, no useful index. The default for Exadata warehouse-style queries | Rows scanned on both sides; spills to temp if the build side exceeds PGA | `HASH JOIN` |
| Sort merge | Non-equality joins (`<`, `>`, `BETWEEN`), or both inputs already sorted | Sorting both inputs | `MERGE JOIN` + `SORT JOIN` |
| Cartesian | One side is truly 1 row, or a missing join condition (usually a bug) | Rows on side 1 x rows on side 2 | `MERGE JOIN CARTESIAN` |

### Nested loops

For each row from the outer (driving) input, Oracle looks up matching rows in the inner input, normally through an index.

```
NESTED LOOPS
  TABLE ACCESS FULL        SMALL_T      <- outer: runs once
  INDEX RANGE SCAN         BIG_T_IX     <- inner: runs once per outer row
  TABLE ACCESS BY INDEX ROWID BIG_T
```

- Fast for small result sets. Returns the first rows immediately.
- Bad when the outer side returns millions of rows: millions of index lookups and single-block reads (`cell single block physical read`).
- Warning sign: the estimate on the outer side is small (for example 1), but the actual is huge. The inner lines will show huge `Starts` / Executions.
- Hints: `leading(outer inner) use_nl(inner) index(inner index_name)`.

### Hash join

Runs in two phases.

1. **Build**: read the first child completely and build an in-memory hash table on the join key. This should be the **smaller** input.
2. **Probe**: read the second child row by row, hash each join key and look it up in the hash table.

```
HASH JOIN
  TABLE ACCESS STORAGE FULL  SMALL_T   <- build (should be smaller)
  TABLE ACCESS STORAGE FULL  BIG_T     <- probe (streamed, never stored)
```

- If the build input fits in the PGA work area, the join is one pass and fast (`optimal`).
- If it does not fit, partitions of both inputs are written to TEMP and re-read (`one-pass` or `multi-pass`). This is what the 317 GB temp spill in the case study was.
- Only equality joins.
- Hints: `leading(build probe) use_hash(probe)`. `swap_join_inputs(t)` makes `t` the build side; `no_swap_join_inputs(t)` makes it the probe side.

### Hash join variants

| Plan text | What it does | Build side |
| --- | --- | --- |
| `HASH JOIN` | Inner join | First child |
| `HASH JOIN OUTER` | Outer join; build side must be the inner (optional) table | First child |
| `HASH JOIN RIGHT OUTER` | Outer join with the roles swapped, so the smaller table can be the build side even if it is the preserved one | First child = the outer-joined table |
| `HASH JOIN SEMI` | `IN` / `EXISTS`; returns each outer row once if any match exists | First child = the main (outer) query table |
| `HASH JOIN RIGHT SEMI` | Same semi join, but builds on the subquery table | First child = the subquery table |
| `HASH JOIN ANTI` | `NOT IN` / `NOT EXISTS` | First child = the main query table |
| `HASH JOIN RIGHT ANTI` | Anti join building on the subquery table | First child = the subquery table |
| `HASH JOIN ANTI NA` / `SNA` | Null-aware anti join for `NOT IN` on nullable columns | As above |

The word **RIGHT** means Oracle swapped the inputs so the subquery (or optional) side is the build table. When the subquery returns few rows and the main table is huge, you want a `RIGHT SEMI` or `RIGHT ANTI` plan.

### Semi and anti joins

- **Semi join** (`IN`, `EXISTS`): keep a row from the main table if at least one match exists. Each main row is returned at most once, however many matches it has.
- **Anti join** (`NOT IN`, `NOT EXISTS`): keep a row only if no match exists.
- `NOT IN` returns no rows at all if the subquery returns any NULL. Prefer `NOT EXISTS` unless the column is `NOT NULL`.
- Rewriting `IN (subquery)` as a join with `SELECT DISTINCT` in the subquery gives the same result and lets you control join order fully with `leading`.

### Sort merge join

Both inputs are sorted on the join key, then merged like two sorted lists.

```
MERGE JOIN
  SORT JOIN
    TABLE ACCESS FULL T1
  SORT JOIN
    TABLE ACCESS FULL T2
```

- Used for range joins (`a.dt BETWEEN b.start_dt AND b.end_dt`) where hash join is impossible.
- On Exadata it is rarely better than a hash join for equality joins. Large sorts also spill to temp.
- Hint: `use_merge(t)`.

### How the optimizer chooses

It estimates the cost of each method and join order from table, column and index statistics, then takes the cheapest. When row estimates are wrong by 100x or more, the cheapest-looking plan can be the slowest in practice. Fix the estimates first (statistics section); use hints when the estimates cannot be fixed.

## Exadata specifics

On Exadata, the storage cells can filter rows and columns before sending data to the database servers. A query is fast when most of the filtering happens on the cells, so the database servers receive only the rows they need.

### Smart scan (offload)

- Shows in the plan as `TABLE ACCESS STORAGE FULL` or `INDEX STORAGE FAST FULL SCAN`, with `storage(...)` predicates.
- Requires a **direct path read**: a full scan of a segment large enough that Oracle bypasses the buffer cache. Parallel query always uses direct path reads.
- The cells apply `WHERE` filters, return only the referenced columns (column projection), decompress HCC data, and apply bloom filters.
- Not offloaded: index range scans, single-block reads, LOB columns stored out of line, and scans served from the buffer cache.

**High offload efficiency does not mean an efficient query.** Offload efficiency is the share of bytes the cells filtered out. A query that reads 2.4 TB to return 20,000 rows shows 99.98% and is still wrong: compare bytes read with rows returned, and look for a missing index or partition pruning (API_LOG monitoring case study).

### Storage indexes

Each cell keeps min/max values per 1 MB region for frequently filtered columns, in memory. A region whose min/max cannot match the predicate is skipped without reading it.

- They are automatic; you cannot create them.
- They work best when data is physically clustered on the filter column, for example rows loaded in date order and filtered by date.
- Check: statistic `cell physical IO bytes saved by storage index`.

### Bloom filters

A bloom filter is a compact bitmap built from the join keys of the hash join's **build** side. Oracle sends it to the cells, and the cells drop probe-side rows whose key cannot match before shipping them.

- Plan lines: `JOIN FILTER CREATE :BF0000` on the build side and `JOIN FILTER USE :BF0000` on the probe side; predicate `SYS_OP_BLOOM_FILTER(:BF0000, col)`.
- A bloom filter only helps if it is built from the **small** side and applied to the **large** side. Built from the large side, it filters almost nothing.
- Mostly used with parallel hash joins. Hints: `px_join_filter(probe_table)` / `no_px_join_filter(probe_table)`.
- Not used for anti joins.

### Hybrid Columnar Compression (HCC)

Compresses data by column (`QUERY LOW/HIGH`, `ARCHIVE LOW/HIGH`). Archive tables such as API_LOG are good candidates. Scans read far fewer bytes, and the cells decompress during smart scan. Single-row updates on HCC are expensive.

### Wait events to know

| Wait event | Meaning | Usually points to |
| --- | --- | --- |
| `cell smart table scan` | Waiting on smart scan results from cells | Normal for big scans; reduce bytes scanned |
| `cell multiblock physical read` | Full scan not offloaded, read through buffer cache | Serial scan below the direct path threshold |
| `cell single block physical read` | Single-block reads (index lookups, rowid fetches) | Nested loops over too many rows |
| `direct path write temp` / `direct path read temp` | Spilling to TEMP | Hash join build side or sort too big for PGA |
| `PX Deq Credit: send blkd` / `PX Deq: Table Q Normal` | PX servers waiting to send or receive | Data redistribution bottleneck or skew |
| `gc cr multi block request` | RAC interconnect block transfer | Scans served from other nodes' caches |
| `enq: KO - fast object checkpoint` | A direct path read (smart scan) waits for the object's dirty buffers to be written first | Full scans of a table that is being changed; much worse on an ADG standby, where redo apply keeps dirtying it. Fix: avoid the full scan (index), or scan less |
| `standby query scn advance` | ADG only: the query waits until redo apply publishes a recent enough standby SCN | Parallel queries on the standby, apply lag, high redo rate. Check `v$dataguard_stats`; prefer serial index-based plans on ADG |
| `gc cr block 2-way` / `gc cr block congested` | Consistent-read block shipped from another RAC instance's cache | Hot table being changed on other instances; congested = the sending LMS was busy |

### Checking offload for a query

```sql
select sql_id,
       round(io_cell_offload_eligible_bytes/1024/1024/1024,1) eligible_gb,
       round(io_interconnect_bytes/1024/1024/1024,1)          returned_gb,
       round(100*(1 - io_interconnect_bytes/nullif(io_cell_offload_eligible_bytes,0)),1) offload_pct
from   gv$sql
where  sql_id = '&sql_id';
```

A low `offload_pct` on a big scan means most bytes travelled to the database servers. Common causes are no selective filter, a filter on an expression that cannot be offloaded, or bloom filters built from the wrong side.

## Parallel execution

A parallel query is split across PX servers. With `parallel(32)`, Oracle usually starts two sets of 32 servers: one set produces rows (for example scans a table), the other consumes them (for example joins them). That is why SQL Monitor showed 65 executions on the PX COORDINATOR line: 64 PX servers plus the coordinator.

### Reading PX plan lines

| Plan line | Meaning |
| --- | --- |
| `PX COORDINATOR` | The query coordinator (your session) collecting results |
| `PX SEND QC (RANDOM)` | PX servers send final rows to the coordinator |
| `PX SEND HASH :TQ10000` | Rows redistributed between server sets by hash of the join key |
| `PX SEND BROADCAST` | Every row is copied to every consumer server |
| `PX RECEIVE` | Consumer side of a table queue |
| `PX BLOCK ITERATOR` | Table split into block ranges (granules) for the scan |
| `PX PARTITION HASH/RANGE ALL` | Table split by partition (partition granules) |
| `:TQ1000n` | Table queue: a data channel between two server sets |

Each `PX SEND` / `PX RECEIVE` pair moves rows between server sets, over the RAC interconnect if the servers are on different nodes. Fewer and smaller redistributions mean a faster query.

### Distribution methods for a parallel join

| Method | How it works | Use when | Hint |
| --- | --- | --- | --- |
| HASH / HASH | Both inputs are redistributed by hash of the join key | Both sides are large | `pq_distribute(t hash hash)` |
| BROADCAST / NONE | The small (build) side is copied to every server; the large side is not moved | One side is small (up to a few million rows) | `pq_distribute(t broadcast none)` |
| NONE / BROADCAST | The probe side is copied; build is not moved | Rare: the second input is the small one | `pq_distribute(t none broadcast)` |
| PARTITION / NONE | One side redistributed to match the other's partitioning | One table partitioned on the join key | `pq_distribute(t partition none)` |
| NONE / NONE (full partition-wise join) | Matching partitions joined by the same server; no redistribution | Both tables partitioned the same way on the join key | `pq_distribute(t none none)` |

In `pq_distribute(t outer inner)`, `t` is the table being joined in (the second input). The first method applies to the rows already joined (the outer input), the second to `t`.

The case study had HASH / HASH with 9.8 billion rows on one side, so all 9.8 billion rows crossed a table queue. BROADCAST / NONE moves only the 7K small-side rows.

### Skew

With HASH distribution, all rows with the same key go to the same PX server. If one key value dominates (a default URN, a NULL, a test value), one server does most of the work while the rest wait.

- Sign in SQL Monitor's Parallel tab: one PX server with far more rows, CPU or time than the others.
- Fixes: filter out junk values, use broadcast distribution, or let 19c handle it automatically with `_px_join_skew_handling` (on by default) when histograms show the popular values.

### Degree of parallelism

- Higher DOP is not always faster. It adds PX server startup, more redistribution and more pressure on PGA and temp.
- Check the *Parallel* tab and the `Px requested / allocated` values in SQL Monitor. A downgraded DOP (fewer servers than requested) means the system was out of PX servers.
- `parallel(32)` on a statement level hint means DOP 32 for every parallel step; `parallel(t 32)` sets it for one table only.

## Statistics and cardinality

The optimizer's row estimates (cardinality) come from statistics. Wrong statistics give wrong estimates, and wrong estimates give the wrong join order and method. Fixing statistics is usually the correct long-term fix; hints are the short-term fix.

### Why estimates go wrong

| Cause | Typical symptom |
| --- | --- |
| Partition stats gathered when the partition was empty or partly loaded | Estimate of a few thousand rows on a partition with billions (the API_LOG_26Q4 case) |
| No stats on a new partition | Estimates taken from global stats or dynamic sampling, often far off |
| Stale global stats after big loads | Table-level estimates off when the query spans many partitions |
| Data skew without a histogram | Popular values estimated like rare ones |
| Correlated columns (`city` and `state`) | Estimate too low because Oracle multiplies the selectivities |
| Functions on columns (`trunc(dt) = ...`, `upper(col)`) | Default selectivity guesses such as 1% |
| Bind variable peeking | Plan built for one value, reused for very different values |
| Out-of-range predicate: a `SYSDATE` window (last 2 minutes) above the column's high value in the stats | Estimate of 1 row on a table that returns thousands (the API_LOG standby case); cardinality feedback may hide it on the next run |

### Check statistics

```sql
select table_name, partition_name, num_rows, blocks, last_analyzed, stale_stats, stattype_locked
from   dba_tab_statistics
where  owner = 'IIBARCH'
and    table_name in ('API_LOG_26Q3','API_LOG_26Q4')
order  by table_name, partition_position;
```

Compare `num_rows` with a real `count(*)` for partitions that look wrong. Check `stattype_locked`: locked stats are never refreshed by the automatic job.

### Gather statistics

One partition:

```sql
exec dbms_stats.gather_table_stats( -
  ownname     => 'IIBARCH', tabname => 'API_LOG_26Q4', -
  partname    => 'NOV_26',  granularity => 'PARTITION', -
  degree      => 32,        estimate_percent => dbms_stats.auto_sample_size);
```

Whole table with incremental global stats, which is recommended for large partitioned archive tables:

```sql
exec dbms_stats.set_table_prefs('IIBARCH','API_LOG_26Q4','INCREMENTAL','TRUE');
exec dbms_stats.set_table_prefs('IIBARCH','API_LOG_26Q4','INCREMENTAL_STALENESS','USE_STALE_PERCENT,USE_LOCKED_STATS');
exec dbms_stats.gather_table_stats('IIBARCH','API_LOG_26Q4', degree => 32);
```

With incremental stats, Oracle keeps a synopsis per partition and builds global stats from them, so later gathers only scan partitions that changed.

### Partitions that are still loading

A current-month partition grows all month, so stats gathered on day 1 are wrong by day 30. Options:

- Gather again after each large load or at month end.
- Copy stats from last month's full partition when the new one is created:

```sql
exec dbms_stats.copy_table_stats('IIBARCH','API_LOG_26Q4', -
     srcpartname => 'OCT_26', dstpartname => 'NOV_26');
```

- Set stats by hand with `dbms_stats.set_table_stats` if you know the expected row count.

### Quick fixes inside one query

- `/*+ dynamic_sampling(t 4) */` makes Oracle sample the table at parse time.
- `/*+ cardinality(t 10000000000) */` tells Oracle how many rows to expect. It is undocumented but widely used; prefer correct stats.
- `/*+ opt_param('optimizer_dynamic_sampling' 11) */` lets Oracle decide sampling automatically for that statement.

## Join tuning hints cheat sheet

Hints reference table **aliases**, not table names. If the query uses `API_LOG_26Q4 a`, the hint must say `a`. A hint with a wrong alias or a syntax error is silently ignored; check the `Hint Report` section of `dbms_xplan` (19c) to see which hints were used.

| Hint | Effect |
| --- | --- |
| `leading(t1 t2 t3)` | Join order: start with t1, then join t2, then t3 |
| `ordered` | Join in `FROM` clause order (older style; prefer `leading`) |
| `use_hash(t)` | Join t using a hash join |
| `use_nl(t)` | Join t using nested loops (t is the inner side) |
| `use_merge(t)` | Join t using sort merge |
| `swap_join_inputs(t)` | Make t the hash join build side |
| `no_swap_join_inputs(t)` | Make t the hash join probe side |
| `pq_distribute(t broadcast none)` | Parallel join: broadcast the rows already joined, do not move t |
| `pq_distribute(t hash hash)` | Parallel join: hash-redistribute both sides |
| `px_join_filter(t)` / `no_px_join_filter(t)` | Force or prevent a bloom filter applied on t |
| `index(t index_name)` | Use this index for t |
| `full(t)` | Full scan t |
| `parallel(n)` / `parallel(t n)` | Statement-level or table-level DOP |
| `no_merge` (inside a subquery or view) | Keep the subquery as a separate block; do not merge it into the main query |
| `unnest` / `no_unnest` (in a subquery) | Allow or prevent turning the subquery into a join |
| `hash_sj` / `hash_aj` (in a subquery) | Use a hash semi / anti join for this subquery |
| `qb_name(name)` | Name a query block so hints elsewhere can reference it (`@name`) |
| `gather_plan_statistics` | Collect actual rows per line, for `ALLSTATS LAST` |
| `monitor` | Force SQL Monitor for a short or serial query |

### Pattern: make a small subquery the build side of a semi join

Instead of hinting the semi join, rewrite it as a join to a distinct subquery. This keeps the same result and makes the join order easy to control.

```sql
select /*+ parallel(32) leading(b a) use_hash(a)
           pq_distribute(a broadcast none) px_join_filter(a) */
       count(*)
from  (select /*+ no_merge */ distinct urn from SMALL_T) b
join   BIG_T a on a.urn = b.urn;
```

### Pattern: nested loops into a large table through an index

```sql
select /*+ leading(b a) use_nl(a) index(a BIG_T_URN_IX) */ ...
from  (select distinct urn from SMALL_T) b
join   BIG_T a on a.urn = b.urn;
```

### Making a plan stick without changing the SQL

If the application's SQL cannot be edited, fix the plan from outside:

- **SQL Plan Baseline**: load the good plan from the cursor cache with `dbms_spm.load_plans_from_cursor_cache`. Oracle then uses only accepted plans for that SQL.
- **SQL Patch** (19c): attach hints to a SQL statement with `dbms_sqldiag.create_sql_patch(sql_id => ..., hint_text => '...')`.
- **SQL Profile**: created by the SQL Tuning Advisor; adjusts estimates for a statement (requires the Tuning Pack).

## Case study: API_LOG_26Q4 vs API_LOG_26Q3

A semi join between two NOV_26 partitions spilled 317 GB to TEMP because stale partition statistics made Oracle build its hash table on 9.8 billion rows instead of 6,962. Rewriting the query to build on the small side returned the result: 67,841,045 rows.

### Original query (1 Dec 2026)

```sql
select /*+ parallel(32) */ count(1)
from   IIBARCH.API_LOG_26Q4 partition (NOV_26)
where  urn in (select urn from IIBARCH.API_LOG_26Q3 partition (NOV_26));
```

### What SQL Monitor showed

| Line | Operation | Estimated rows | Actual rows | Notes |
| --- | --- | --- | --- | --- |
| 5 | HASH JOIN SEMI | 1,487 | 2,852 | 81.3 MB memory, 316.9 GB temp, about 75% of activity |
| 6 | JOIN FILTER CREATE :BF0000 | 8,807 | 9,830 M | Bloom filter built from the huge side |
| 8 | PX SEND HASH :TQ10000 | 8,807 | 9,830 M | All 9.8 billion rows redistributed; about 21% of activity |
| 10 | TABLE ACCESS STORAGE FULL API_LOG_26Q4 | 8,807 | 9,830 M | 6 TB read |
| 13 | JOIN FILTER USE :BF0000 | 14 M | 6,962 | Bloom filter on the tiny side: no benefit |
| 15 | TABLE ACCESS STORAGE FULL API_LOG_26Q3 | 14 M | 6,962 | 696 KB read |

Values were read from photos of the screen, so treat them as approximate.

### Diagnosis

1. **Wrong estimates.** Q4's NOV_26 partition was estimated at 8,807 rows but held about 9.8 billion. Q3's was estimated at 14 M but held 6,962. The partition stats were stale or gathered when the partition was nearly empty.
2. **Wrong build side.** Believing Q4 was tiny, the optimizer made it the hash join build side. 9.8 billion keys could not fit in 81 MB of PGA, so the join spilled 317 GB to TEMP.
3. **Wrong distribution.** HASH / HASH distribution sent all 9.8 billion rows across a table queue.
4. **Useless bloom filter.** Built from the large side and applied to the 6,962-row side, so the cells filtered nothing on the 6 TB scan.

### Fix applied

```sql
select /*+ parallel(32) leading(b a) use_hash(a)
           pq_distribute(a broadcast none) px_join_filter(a) */
       count(*)
from  (select /*+ no_merge */ distinct urn
       from   IIBARCH.API_LOG_26Q3 partition (NOV_26)) b
join   IIBARCH.API_LOG_26Q4 partition (NOV_26) a
       on a.urn = b.urn;
```

Result: **67,841,045**. That is the number of Q4 rows whose URN appears in Q3, not the number of Q3 rows (6,962). Each Q3 URN matches about 9,700 Q4 rows on average.

- The 7K Q3 URNs become the build side and fit in memory: no temp spill.
- They are broadcast to all PX servers, so the 9.8 billion Q4 rows are never redistributed.
- The bloom filter is built from Q3 and applied to the Q4 scan, so the cells return only matching rows.

![API_LOG semi join before and after the rewrite](images/exadata_tuning_case_study.png)

The same two scans, with the roles swapped: the 6,962-row side is built in memory and its bloom filter cuts the 9.8-billion-row scan on the cells.

### Permanent fix

Gather stats on both partitions (Statistics section), then re-run the original SQL. It should choose `HASH JOIN RIGHT SEMI` with Q3 as the build side without any hints.

### Open questions

- Elapsed time of the rewritten query has not been recorded yet. Capture its SQL Monitor report for comparison.
- Why does API_LOG_26Q3 (a Q3 table) have 6,962 rows in a NOV_26 partition?
- Is the average of ~9,700 Q4 rows per URN real, or do a few default / junk URNs dominate? Check with a `group by urn order by count(*) desc` on the joined rows.

## Case study: API_LOG and BACKEND_LOG monitoring queries (primary vs Active Data Guard)

Two "last few minutes" monitoring queries full-scan 2.4 TB and 274 GB to return 17,570 to 4.1 million rows, because the time filter `REQUEST_DATE_TIME >= SYSDATE - n minutes` neither prunes a partition nor uses an index. On the Active Data Guard standby the same scan also waits on `enq: KO - fast object checkpoint` and `standby query scn advance`, which made it 3.6x slower than on the primary. Offload efficiency is 99.8 to 99.98%, so the cells are doing their job; the problem is reading terabytes at all.

### The three reports (2 Dec 2026)

| Report | Database | SQL | What it does |
| --- | --- | --- | --- |
| [`sqlmonitor_2185x2mtja1sh`](sqlmonitor_2185x2mtja1sh_12020408%2B0530.html) | MIBPRCDB (primary), inst 1, 15:09 | API_LOG error summary, serial, SQL Developer | Errors in the last 2 minutes, grouped |
| [`sqlmonitor_04q2y3x4za4bs`](sqlmonitor_04q2y3x4za4bs_12020401%2B0530.html) | MIBDRCDB (ADG standby), inst 3, 15:57 | The same SQL (different `sql_id` only because of whitespace) | Same plan hash 3587186144 |
| [`sqlmonitor_1m6gmt693qv59`](sqlmonitor_1m6gmt693qv59_12020406%2B0530.html) | MIBDRCDB (ADG standby), inst 2, 16:03 | BACKEND_LOG partition DEC_26, `PARALLEL(4)`, JarRsrcLoader | Top 10 APIs by error % in the last 10 minutes |

```sql
-- API_LOG query (both 2185x2mtja1sh and 04q2y3x4za4bs)
SELECT broker_eg, broker_name, error_code, error_description, url, api_name, sup_url, COUNT(*) AS cnt
FROM   eisapp.api_log
WHERE  request_date_time >= SYSDATE - INTERVAL '02' MINUTE
AND   (substr(error_code,3,3) IN ('001','002','007','051','014','111','570','569','052','005','077','003','017','015')
       AND error_code <> '00014' OR error_code IN ('401','500'))
AND    error_description IS NOT NULL
AND    error_description NOT LIKE '%No active transaction found, please do check GCC machine and retry%'
GROUP  BY broker_eg, broker_name, error_code, error_description, url, api_name, sup_url
ORDER  BY cnt DESC;
```

### What SQL Monitor showed

| Metric | API_LOG on primary | API_LOG on standby | BACKEND_LOG on standby (DOP 4) |
| --- | --- | --- | --- |
| Plan | `PARTITION RANGE ALL` (1-2) + `TABLE ACCESS STORAGE FULL` | Same | `PX BLOCK ITERATOR` on partition 2 + `TABLE ACCESS STORAGE FULL` |
| DB time | 32 s | 115 s | 479 s (over 139 s wall clock) |
| Top time | CPU 17 s, I/O 11 s, cluster 5 s | KO enqueue 71 s, CPU 24 s, cluster 13 s | `standby query scn advance` 380 s, I/O 83 s |
| Bytes read on the cells | 2.40 TB | 2.41 TB | 274 GB |
| Bytes returned to the DB servers | 428 MB | 375 MB | 508 MB |
| Offload efficiency | 99.98% | 99.98% | 99.81% |
| Buffer gets | 293 M | 295 M | 34 M |
| Estimated rows from the scan | 18,527 | 1 | 522,941 |
| Actual rows from the scan | 21,730 | 17,570 | 4,149,336 |
| Groups / rows fetched | 224 / 50 | 180 / 50 | 704 groups, 574 after `HAVING`, 10 returned |

### Diagnosis

1. **The time filter does not reduce the I/O.** The plan says `PARTITION RANGE ALL`, so API_LOG is not partitioned on `REQUEST_DATE_TIME` and there is no index on it. To find 2 minutes of rows, Oracle reads every byte of both partitions. That is about 137 MB read per row returned.
2. **High offload efficiency is not the same as efficient.** 99.98% means the cells discarded 99.98% of what they read. It says nothing about whether they needed to read it. Always compare bytes read with rows returned.
3. **`enq: KO - fast object checkpoint` on the standby (62% of samples).** A smart scan is a direct path read, so the object's dirty buffers must be written to disk first. On the standby, redo apply keeps dirtying API_LOG blocks (the table is inserted into all day on the primary), so every scan waits for that checkpoint. The primary run had almost none of it.
4. **`standby query scn advance` on the standby (80% of the BACKEND_LOG time).** The query waits until redo apply has published a standby SCN recent enough for a consistent read. Here it hit the 4 PX servers on the scan line (360 samples) and the coordinator (20): the PX servers started scanning 26 s after the query began and returned their first row at 69 s. Expect it to grow with apply lag and redo rate.
5. **Out-of-range estimates.** `SYSDATE - 2 minutes` is above the column's high value in the statistics, so the standby estimated 1 row. The primary showed 18,527 only because cardinality feedback (`cardinality_feedback yes` in the plan notes) corrected the cursor after an earlier run. BACKEND_LOG was underestimated 8x. Here it did not change the plan (a full scan was the only access path), but it would once an index exists.
6. **Duration is not DB time.** SQL Developer fetched only 50 rows and kept the cursor open, so the standby report shows `EXECUTING` for 217 s although the work ended at 115 s. For PX queries DB time adds up all PX servers, so 479 s of DB time ran in 139 s.
7. **Parameter drift between primary and standby.** The primary's outline carries `OPT_PARAM('_px_adaptive_dist_method' 'off')`, `OPT_PARAM('_optimizer_strans_adaptive_pruning' 'false')` and `OPT_PARAM('_optimizer_nlj_hj_adaptive_join' 'false')`; the standby's does not. The BACKEND_LOG run used `optimizer_dynamic_sampling 8`. Check whether these differences are intended.
8. **Error description is an extended VARCHAR2.** `INTERNAL_FUNCTION("ERROR_DESCRIPTION" /*+ LOB_BY_VALUE */)` in the predicates means the column is over 4,000 bytes (`MAX_STRING_SIZE = EXTENDED`) and stored as a LOB. Filtering and grouping on it costs CPU; keep it out of indexes.

### Checks to run first

```sql
-- Partition key and partitioning type
select name, column_name, column_position from dba_part_key_columns
where  owner = 'EISAPP' and name in ('API_LOG','BACKEND_LOG');

select table_name, partitioning_type, interval, partition_count from dba_part_tables
where  owner = 'EISAPP' and table_name in ('API_LOG','BACKEND_LOG');

-- Existing indexes
select table_name, index_name, column_name, column_position
from   dba_ind_columns
where  table_owner = 'EISAPP' and table_name in ('API_LOG','BACKEND_LOG')
order  by table_name, index_name, column_position;

-- How stale the stats are
select table_name, partition_name, num_rows, last_analyzed, stale_stats
from   dba_tab_statistics
where  owner = 'EISAPP' and table_name in ('API_LOG','BACKEND_LOG');

-- Run on the standby: apply lag (feeds 'standby query scn advance')
select name, value, time_computed from v$dataguard_stats
where  name in ('apply lag','transport lag');

-- Did a storage index skip any of the 2.4 TB? Run the query, then in the same session:
select n.name, round(s.value/1024/1024/1024,1) gb
from   v$mystat s join v$statname n on n.statistic# = s.statistic#
where  n.name in ('cell physical IO bytes eligible for predicate offload',
                  'cell physical IO bytes saved by storage index',
                  'cell physical IO interconnect bytes returned by smart scan');
```

### Fix

Give the time filter an access path. An index on `REQUEST_DATE_TIME` turns a 2.4 TB scan into a range scan of the last few minutes. Rows arrive in time order, so the matching rows sit in a small number of adjacent blocks. Index reads go through the buffer cache, so the KO enqueue also disappears on the standby.

Create the indexes on the **primary**; the standby receives them through redo apply. Create them invisible first and test from a session before letting all SQL use them.

```sql
-- API_LOG: about 20,000 rows per 2 minutes, table access by rowid is cheap
create index eisapp.api_log_reqdt_ix
  on eisapp.api_log (request_date_time, error_code)
  local online invisible parallel 16;
alter index eisapp.api_log_reqdt_ix noparallel;

-- BACKEND_LOG: 4.1 M rows per 10 minutes, so make the index cover the query
-- (no table access at all)
create index eisapp.backend_log_reqdt_ix
  on eisapp.backend_log (request_date_time, api_name, sys_broker, error_code)
  local online invisible parallel 16;
alter index eisapp.backend_log_reqdt_ix noparallel;

-- Test (works on the ADG standby too)
alter session set optimizer_use_invisible_indexes = true;
-- run both queries with /*+ monitor */ and compare with these reports

-- When the tests are good
alter index eisapp.api_log_reqdt_ix visible;
alter index eisapp.backend_log_reqdt_ix visible;
```

For BACKEND_LOG, drop `PARALLEL(04)` once the index is in place. A serial index range scan avoids PX start-up, the PX waits on `standby query scn advance`, and the direct path read that triggers KO.

**Cost of the indexes.** Every insert into API_LOG and BACKEND_LOG now also maintains the index. A right-growing date index on a table inserted from many RAC instances can show `enq: TX - index contention` and `gc buffer busy` on the primary. Check the insert rate and watch those waits for a day after making the index visible.

**Longer-term alternative.** Interval partitioning by `REQUEST_DATE_TIME` (daily) would let the filter prune to today's partition with no extra index. It is a bigger change (online redefinition or `alter table ... modify partition by ... online`) and changes how old data is archived.

### Expected result

Not measured yet. With the index, the API_LOG query should read a few MB instead of 2.4 TB and finish in seconds on both databases. If the API_LOG query runs every 2 minutes, today's plan reads about 1.7 PB a day on the cells (720 runs x 2.4 TB).

### Open questions

- What is API_LOG partitioned on, and why only 2 partitions for 2.4 TB?
- How often do these two queries run, and from where (the BACKEND_LOG one comes from a Java job, JarRsrcLoader)?
- Is the redo apply lag on MIBDRCDB normally low? Capture `v$dataguard_stats` during the next run.
- Are the three hidden optimizer parameters on the primary meant to be different on the standby?

## Tuning workflow and diagnostic scripts

Work from evidence: find where the time goes, find where the estimates first go wrong, fix the cause, then compare before and after.

### Checklist

1. Get the `sql_id` and the SQL Monitor report.
2. Find the lines with the most Activity %, Temp and IO Bytes. That is where the time goes.
3. On those lines and their children, compare estimated and actual rows. Find the lowest line where they differ by 10x or more.
4. Check the join order: is the smaller input the build side (first child) of each hash join?
5. Check the join method: nested loops over millions of rows, or a hash join where an index lookup on a few rows would do?
6. Check PX distribution: are large row sets being HASH-redistributed when one side is small enough to broadcast?
7. Check Exadata offload: `STORAGE FULL` scans with `storage()` predicates, bloom filters on the large side, a reasonable offload percentage.
8. Check statistics for every table and partition involved.
9. Fix the cause: statistics first, then the SQL (rewrite or hints), then plan baseline or SQL patch if the SQL cannot change.
10. Re-run and compare elapsed time, temp, I/O bytes and offload with the original report.

### Find the SQL

```sql
select inst_id, sql_id, sql_exec_id, status, username,
       round(elapsed_time/1e6) elapsed_s, px_servers_allocated,
       substr(sql_text,1,80) sql_text
from   gv$sql_monitor
where  sql_text like '%API_LOG%'
order  by sql_exec_start desc;
```

### SQL Monitor report

```sql
set long 10000000 longchunksize 10000000 linesize 400 pagesize 0 trimspool on
spool sqlmon_&sql_id..txt
select dbms_sqltune.report_sql_monitor(sql_id => '&sql_id', type => 'TEXT', report_level => 'ALL') from dual;
spool off
```

For the interactive HTML version (best for sharing), use `type => 'ACTIVE'` and spool to an `.html` file.

### Plan with actual rows

Run the query once with the `gather_plan_statistics` hint (or `alter session set statistics_level = all`), then:

```sql
select * from table(dbms_xplan.display_cursor('&sql_id', null,
       'ALLSTATS LAST +PREDICATE +OUTLINE +PARALLEL +PEEKED_BINDS +NOTE'));
```

### Plan history (did the plan change?)

```sql
select sql_id, plan_hash_value, min(begin_interval_time) first_seen,
       max(end_interval_time) last_seen,
       round(sum(elapsed_time_delta)/nullif(sum(executions_delta),0)/1e6,1) avg_s
from   dba_hist_sqlstat join dba_hist_snapshot using (snap_id, dbid, instance_number)
where  sql_id = '&sql_id'
group  by sql_id, plan_hash_value
order  by first_seen;

select * from table(dbms_xplan.display_awr('&sql_id', null, null, 'ALL'));
```

### Where the time goes per plan line (ASH)

```sql
select sql_plan_line_id, sql_plan_operation, sql_plan_options,
       nvl(event,'ON CPU') event, count(*) samples
from   gv$active_session_history
where  sql_id = '&sql_id'
group  by sql_plan_line_id, sql_plan_operation, sql_plan_options, nvl(event,'ON CPU')
order  by samples desc;
```

### Temp usage of running sessions

```sql
select s.inst_id, s.sid, s.sql_id, u.tablespace, u.segtype,
       round(u.blocks * p.value / 1024/1024/1024, 1) temp_gb
from   gv$tempseg_usage u
join   gv$session s on s.saddr = u.session_addr and s.inst_id = u.inst_id
join   v$parameter p on p.name = 'db_block_size'
order  by temp_gb desc;
```

## Plan analysis log

One row per query analysed, newest first. Each new plan gets a row here and, if it is worth keeping, its own case study section above.

| Date | SQL / tables | Problem found | Fix | Before | After |
| --- | --- | --- | --- | --- | --- |
| 2 Dec 2026 | EISAPP.API_LOG error summary (`2185x2mtja1sh` on primary, `04q2y3x4za4bs` on ADG standby) | No partition pruning or index for `REQUEST_DATE_TIME >= SYSDATE - 2 min`: full scan of 2.4 TB for ~20K rows; on standby 62% of time on `enq: KO - fast object checkpoint`; out-of-range estimate of 1 row | Local index on `(request_date_time, error_code)`, created invisible on primary and tested first | Primary 32 s DB time, standby 115 s; 2.4 TB read each run | Not yet measured |
| 2 Dec 2026 | EISAPP.BACKEND_LOG partition DEC_26 top-10 error % (`1m6gmt693qv59`, ADG standby, DOP 4) | Same full scan problem (274 GB for 4.1 M rows); 80% of DB time on `standby query scn advance` in the PX servers; estimate 8x low | Covering local index on `(request_date_time, api_name, sys_broker, error_code)`; run serial | 479 s DB time, 139 s wall clock | Not yet measured |
| 1 Dec 2026 | API_LOG_26Q4 vs API_LOG_26Q3, NOV_26 semi join | Stale partition stats; hash join built on 9.8 B rows; HASH/HASH distribution | Rewrite with `leading(b a)`, broadcast, bloom filter on Q4; gather partition stats | 317 GB temp spill | Returned 67,841,045; elapsed time not yet recorded |
