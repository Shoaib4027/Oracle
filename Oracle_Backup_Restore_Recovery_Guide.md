# Oracle Backup, Restore and Recovery Guide

**Environment:** Oracle 19c (19.32), RAC, 1 PDB, Data Guard
**Backup tool:** Commvault (RMAN via SBT_TAPE)
**Status:** Draft built from `backup_and_resotre.txt`. Items marked **[CONFIRM]** need a value only you can supply. Commands have not been run in your environment; test them in non-production first.

---

## 1. Environment

| Item | Value |
|---|---|
| Version | 19c, 19.32 |
| Architecture | RAC + Data Guard |
| Primary | `MIBPRCDB` |
| Standby | `MIBDRCDB` |
| PDB | `MIIBDRDB` |
| Backup tool | Commvault (media agent, SBT_TAPE) |
| Control file autobackup | ON |
| Snapshot control file | `+EISDATA/MIBDRCDB/snapcf_MIBDRCDB1.f` (shared ASM, correct for RAC) |
| TDE | **Enabled.** Backups cannot be restored without the wallet. See `TDE_POA.txt` and section 7.9. |
| Flashback Database | **OFF** (affects scenarios 7.3, 7.8 and Data Guard reinstate, see section 2) |
| Where backups run | **On the standby (`MIBDRCDB`)** |
| Database size (PDB `MIIBDRDB`) | **Allocated: 112,421 GB (about 110 TB). Used (segments): 19,490 GB (about 19 TB). Free: about 83%.** Schema `EISAPP` holds 19,425 GB (about 99.7% of the data). |
| Database size (`CDB$ROOT`) | 287 GB allocated, 74 GB used |

**Why the size matters for backup and restore**
- The 7 to 8 day restore of about 110 TB is a sustained rate of about 170 MB/s. That is a plausible tape rate, so the restore time is explained by the **allocated** size, not by a fault.
- A restore recreates datafiles at their **full allocated size**. The restoration server needs more than **110 TB** of free storage, although only 19 TB holds data.
- Level 0 backups show about 110 TB input, which matches the allocated size. This suggests the backups include the free space (TDE-encrypted tablespaces generally cannot skip unused blocks; confirm with `v$backup_datafile` blocks versus datafile size). If so, **reclaiming unused space would shrink every backup and restore proportionally.**
- Rough effect at the same speed: restoring about 20 to 25 TB instead of 110 TB would take roughly 1.5 to 2 days instead of 7 to 8.
- The recorded level 0 durations (about 110 TB in 2 to 3 hours) are faster than tape can plausibly move data. Check how Commvault reports sizes (for example deduplication or synthetic full), so the 110 TB input is not taken as the real transfer.

Queries to re-run across all containers (run as SYSDBA in CDB$ROOT), plus free space per tablespace:
```sql
SELECT ROUND(SUM(bytes)/1024/1024/1024) AS datafiles_gb FROM v$datafile;
SELECT ROUND(SUM(bytes)/1024/1024/1024) AS tempfiles_gb FROM v$tempfile;
SELECT con_id, ROUND(SUM(bytes)/1024/1024/1024) AS gb FROM cdb_segments GROUP BY con_id ORDER BY con_id;
SELECT ROUND(SUM(bytes)/1024/1024/1024) AS redo_gb FROM v$log;
```

## 2. Requirements

| Requirement | Value |
|---|---|
| RTO | 45 minutes |
| RPO | **Not defined. Define it.** |
| Retention | One full database backup kept for 1 month |

**Realism check on RTO.** Your restore from Commvault tape runs for **7 to 8 days** on a restoration server. A 45-minute RTO is therefore only achievable through **Data Guard failover or switchover** (section 7.12), never through an RMAN restore. Treat the two as separate targets:

| Scenario | Recovery method | Realistic RTO |
|---|---|---|
| Primary lost, standby healthy | Data Guard failover | Within 45 minutes (target) |
| Logical error, corruption on both sites, loss of both sites | Restore from Commvault tape (section 7.15) | **7 to 8 days at current speed** |

The 7 to 8 days is a business risk to report. It cannot be shortened by documentation; it needs faster restore paths, for example Flashback Database, a delayed or snapshot standby, disk-based backup copies, or more parallel streams from Commvault.

**RPO (recommended).** Needs business sign-off. Suggested targets:

| Scenario | Suggested RPO | Basis |
|---|---|---|
| Data Guard failover | Seconds to 5 minutes (zero if you run SYNC / Maximum Availability and the network allows it) | Redo is about 10 TB/day (about 115 MB/s average), so test SYNC performance before committing to zero |
| Restore from tape | 30 minutes now, 15 minutes target | Archivelog backups run about every 16 to 20 minutes and take 5 to 10 minutes each, so worst-case loss is about 30 minutes |
| Logical error | Back to the last good archivelog backup | No Flashback available |

To reach 15 minutes on tape: run archivelog backups every 10 minutes and keep the standby apply lag alert at 5 minutes. Record the agreed values here: **[CONFIRM]**.

**Flashback Database is OFF.** Without it:
- A bad change can only be undone by restoring (7 to 8 days) or by Data Pump/clone methods.
- A failed-over primary cannot be reinstated; it must be rebuilt, which on a database of this size takes a long time.

Options: (1) enable it on both databases with a short retention (1 to 4 hours) after sizing it with `v$flashback_database_stat`, remembering that redo of this volume produces large flashback logs; (2) use guaranteed restore points only before planned changes; (3) accept the risk and document it. A decision is needed: **[CONFIRM]**.

## 3. Current backup design (observed)

| Backup | Schedule observed | Notes |
|---|---|---|
| Level 0 (incremental base) | Saturday, starts about 00:20, ends 02:30 to 03:50 | Seen 14 Nov and 28 Nov |
| Level 1 differential | Daily, starts about 00:20 | About 1 to 2.7 TB per run |
| Archivelog | Every 16 to 20 minutes (about 90 jobs/day) | Device SBT_TAPE |
| Control file | Autobackup ON | Format `%F` |

**RMAN configuration (from `SHOW ALL` on `MIBDRCDB`):**
- Retention policy `REDUNDANCY 1` (default).
- Archivelog deletion policy `NONE` (default).
- Encryption `OFF`, compression `BASIC` (default).
- Parallelism 32 for both SBT_TAPE and DISK.
- Backup optimization `OFF`.

Your note says this configuration may not be what Commvault uses. Commvault normally sets its own channels and options per job. **[CONFIRM]** how Commvault sets retention, so that "1 month" is enforced in Commvault and not by RMAN `REDUNDANCY 1`.

## 4. Findings from the backup history (act on these)

1. **About a 10-day gap with no backups (explained, resolved).** No archivelog, level 0 or level 1 jobs between 17 Nov midday and 27 Nov 15:39, and no Saturday 21 Nov level 0. **Cause: a storage-level issue, backups were turned off, resumed after the fix.** Notes:
   - The 6.2 TB archivelog job on 27 Nov shows the standby kept the archivelogs through the gap, so the log chain looks continuous. Confirm with `RESTORE ARCHIVELOG FROM TIME 'SYSDATE-14' VALIDATE;` and `LIST BACKUP OF ARCHIVELOG ...` that every sequence from 17 Nov to 27 Nov exists.
   - Recovery to a point inside the gap is possible only from the 14 Nov level 0, the level 1 backups up to 17 Nov and the archivelogs, so verify that chain.
   - Add alerting so a pause like this is noticed on day 1 (section 6).
2. **Large catch-up job.** The first job after the gap backed up 6.21 TB of archivelogs in 2.5 hours. Check that the FRA or archive destination did not fill.
3. **Archivelog volume increased sharply.** Jobs were under 1 GB in early November and about 250 GB by 17 Nov. Around 140 to 190 GB per 20 minutes on 30 Nov is roughly 10 TB/day of redo. Find the cause (batch job, index rebuilds, loads) and size the FRA, tape bandwidth and standby lag around it.
4. **Failed level 1 on 5 Nov** (session 170709, `DB INCR`, FAILED after 2h14m). The next job on 5 Nov ran at 20:12. Check the Commvault logs for the cause.
5. **Missed archivelog runs on some days** (for example 17 Nov: 46 jobs, 13 Nov: 68, 30 Nov so far: 62 as of 19:46). Investigate whether these are failures or schedule changes.
6. **`ARCHIVELOG DELETION POLICY TO NONE`.** In a RAC + Data Guard setup this lets archivelogs be deleted before they are applied on the standby or backed up. Recommended: `CONFIGURE ARCHIVELOG DELETION POLICY TO APPLIED ON ALL STANDBY BACKED UP 1 TIMES TO SBT_TAPE;` on the primary (adjust to your policy). Apply on the database where deletion happens.
7. **Backups are not encrypted** (`ENCRYPTION OFF`). If the database uses TDE, tablespaces are already encrypted in the backup, but the control file and non-encrypted data are not. Decide whether Commvault encrypts on tape.
8. **Level 1 labelled "UNKNOWN (check base backup)"** on 12 Nov. The history window did not show its level 0, so check that a valid level 0 exists for the restore chain.

## 5. Pre-requisites for any restore

- Know the DBID: `SELECT dbid FROM v$database;` (record it here: **[CONFIRM]**).
- Commvault: client, subclient names, media agent and the restore procedure or runbook. **[CONFIRM]** The procedure is currently unknown to you: ask the Commvault/backup team to document it (section 7.15 lists the questions).
- **Backups are taken on the standby.** Backups from a standby can be used to restore the primary (same DBID), but note: control file autobackups taken on the standby are **standby control files**. When restoring to a new server as a primary, plan for converting it (for example `ALTER DATABASE ACTIVATE STANDBY DATABASE` after recovery) or take a primary control file backup too. Test this on the restoration server before relying on it.
- Backup catalog: control file only (`using target database control file instead of recovery catalog`). If the control file is lost, restore it from the autobackup (`%F`).
- Spfile and control file autobackup location in Commvault.
- TDE wallet backup (section 7.9), if TDE is used.
- Enough disk space (ASM) for the restore, and the SBT channel configuration for Commvault.
- Commvault RMAN library path for `ALLOCATE CHANNEL ... PARMS 'SBT_LIBRARY=...'`. **[CONFIRM]**

## 6. Backup validation and monitoring

Run these regularly (weekly at least):

```sql
-- Latest backup per type
LIST BACKUP SUMMARY;
RESTORE DATABASE VALIDATE;
RESTORE ARCHIVELOG ALL VALIDATE;   -- or FROM TIME 'SYSDATE-7'
REPORT NEED BACKUP;
REPORT UNRECOVERABLE;
CROSSCHECK BACKUP;
DELETE EXPIRED BACKUP;             -- only after reviewing the crosscheck
```

```sql
-- Archivelog gaps / recovery area use
SELECT * FROM v$recovery_area_usage;
SELECT name, space_limit/1024/1024/1024 AS limit_gb, space_used/1024/1024/1024 AS used_gb FROM v$recovery_file_dest;
```

Also alert on: backup job failed, no archivelog backup for more than 30 minutes, FRA above 80%, standby apply lag above your threshold, and no successful level 0 in the last 8 days.

**Restore test:** restore the database to a scratch host at least quarterly, record the actual time and compare it with the 45-minute RTO.

## 7. Restore and recovery scenarios

General notes for all scenarios:
- Use the Commvault RMAN channel settings (section 5). The examples show `RUN` blocks; add your `ALLOCATE CHANNEL` lines for SBT_TAPE.
- On RAC, shut down all instances before a full restore and bring up one instance (`STARTUP MOUNT`, `cluster_database=false` if required) for the restore, then re-enable RAC.
- Always connect with `rman target / ` on the node doing the restore.
- Keep recovery in `NOCATALOG` mode only if the control file is intact. Otherwise restore the control file first.

### 7.1 Complete database restore and recovery (datafiles lost, control file intact)

```
rman target /
STARTUP MOUNT;
RESTORE DATABASE;
RECOVER DATABASE;
ALTER DATABASE OPEN;
```
If archivelogs are on tape, RMAN pulls them through Commvault. Open the PDB after: `ALTER PLUGGABLE DATABASE ALL OPEN;`

### 7.2 Complete loss, including control files (disaster recovery from tape)

1. Restore the SPFILE from autobackup:
   ```
   STARTUP NOMOUNT;
   SET DBID <dbid>;
   RESTORE SPFILE FROM AUTOBACKUP;
   STARTUP FORCE NOMOUNT;
   ```
2. Restore the control file:
   ```
   RESTORE CONTROLFILE FROM AUTOBACKUP;
   ALTER DATABASE MOUNT;
   ```
3. Restore the TDE wallet to `WALLET_ROOT/tde` before restoring data, if TDE is used.
4. Restore and recover:
   ```
   RESTORE DATABASE;
   RECOVER DATABASE;
   ALTER DATABASE OPEN RESETLOGS;
   ```
5. After `RESETLOGS`: take a new level 0 backup immediately, and **rebuild the standby** (section 7.12), since the standby no longer matches the new incarnation.

### 7.3 Point-in-time recovery (database)

Use for a logical error (bad delete, wrong deploy). Check Flashback first (section 7.8); it is faster.
```
STARTUP MOUNT;
RUN {
  SET UNTIL TIME "TO_DATE('2026-11-30 17:30:00','YYYY-MM-DD HH24:MI:SS')";
  RESTORE DATABASE;
  RECOVER DATABASE;
}
ALTER DATABASE OPEN RESETLOGS;
```
Alternatives: `SET UNTIL SCN <scn>;` or `SET UNTIL SEQUENCE <n> THREAD <t>;`. Afterwards: new level 0 and a standby rebuild or flashback of the standby.

### 7.4 Tablespace restore and recovery (database stays open)

```
ALTER TABLESPACE <tbs> OFFLINE IMMEDIATE;   -- from CDB root, or inside the PDB
RESTORE TABLESPACE <tbs>;
RECOVER TABLESPACE <tbs>;
ALTER TABLESPACE <tbs> ONLINE;
```
For a PDB tablespace: `RESTORE TABLESPACE <PDB>:<tbs>;` (or connect to the PDB).

### 7.5 Datafile restore and recovery

```
ALTER DATABASE DATAFILE <n> OFFLINE;
RESTORE DATAFILE <n>;
RECOVER DATAFILE <n>;
ALTER DATABASE DATAFILE <n> ONLINE;
```
Restore to a different location: `SET NEWNAME FOR DATAFILE <n> TO '+DATA';` then `SWITCH DATAFILE <n>;` after the restore.

### 7.6 Pluggable database restore and recovery (`MIIBDRDB`)

Full PDB restore:
```
ALTER PLUGGABLE DATABASE MIIBDRDB CLOSE IMMEDIATE INSTANCES=ALL;
RESTORE PLUGGABLE DATABASE MIIBDRDB;
RECOVER PLUGGABLE DATABASE MIIBDRDB;
ALTER PLUGGABLE DATABASE MIIBDRDB OPEN INSTANCES=ALL;
```
PDB point-in-time recovery (needs an auxiliary location; the CDB stays open):
```
RUN {
  SET UNTIL TIME "TO_DATE('2026-11-30 17:30:00','YYYY-MM-DD HH24:MI:SS')";
  RESTORE PLUGGABLE DATABASE MIIBDRDB;
  RECOVER PLUGGABLE DATABASE MIIBDRDB AUXILIARY DESTINATION '+DATA';
}
ALTER PLUGGABLE DATABASE MIIBDRDB OPEN RESETLOGS;
```
With Data Guard, check the standby after PDB PITR (see 7.12).

### 7.7 Lost control file

- If one multiplexed copy remains: shut down, copy a good copy over the bad one, start up.
- If all are lost: use scenario 7.2 step 2 (`RESTORE CONTROLFILE FROM AUTOBACKUP`), then `RECOVER DATABASE` and `OPEN RESETLOGS`.
- Alternative: rebuild from the standby control file (`RESTORE STANDBY CONTROLFILE`) is for standby only.

### 7.8 Flashback (if enabled) and recovery of dropped objects

**Flashback Database is OFF** in this environment, so Flashback Database and Flashback PDB below are **not available** until it is enabled (see section 2). Flashback Table (needs enough undo retention) and Flashback Drop (needs the recycle bin ON) work without it.

- Flashback Table: `FLASHBACK TABLE <t> TO TIMESTAMP ...;` (row movement must be enabled).
- Dropped table: `FLASHBACK TABLE <t> TO BEFORE DROP;`
- Flashback Database (CDB): `FLASHBACK DATABASE TO TIMESTAMP ...;` then `OPEN RESETLOGS`.
- Flashback PDB: `FLASHBACK PLUGGABLE DATABASE <pdb> TO ...;`
- Without Flashback: recover to a clone using RMAN (section 7.10) and export the object with Data Pump.

### 7.9 Restore when TDE is used

1. Restore the wallet (`ewallet.p12`, `cwallet.sso`) to `<WALLET_ROOT>/tde` before `RESTORE DATABASE`.
2. Set `WALLET_ROOT` and `TDE_CONFIGURATION` in the restored spfile.
3. Open the keystore before opening the database.
4. If the master key rotated after the backup, make sure the wallet version used matches the backup, or keep all wallet versions.
Without the wallet the encrypted data cannot be restored. See `TDE_POA.txt`.

### 7.10 Restore to a different host (clone or refresh)

Duplicate from backup (no impact on production):
```
rman target sys/<password>@PROD auxiliary sys/<password>@AUX
DUPLICATE TARGET DATABASE TO <AUXDB>
  UNTIL TIME "TO_DATE('2026-11-30 17:30:00','YYYY-MM-DD HH24:MI:SS')"
  NOFILENAMECHECK;
```
Requirements: the auxiliary host has the Commvault agent, the same ORACLE_HOME version, space, and the wallet if TDE is used. Do not run this against production names.

### 7.11 Block corruption

```
VALIDATE DATABASE;                               -- or CHECK LOGICAL
SELECT * FROM v$database_block_corruption;
RECOVER CORRUPTION LIST;                         -- repairs listed blocks
```
Or `RECOVER DATAFILE <n> BLOCK <b>;`. If Active Data Guard is in use, automatic block repair from the standby may happen first.

### 7.12 Data Guard: standby loss, rebuild and failover

**Switchover (planned):** see the switchover runbook and the Jenkins pipeline. Validate with `DGMGRL> VALIDATE DATABASE`.

**Failover (primary lost):**
```
DGMGRL> FAILOVER TO MIBDRCDB;
```
Then reinstate the old primary with `REINSTATE DATABASE` (needs Flashback Database), or rebuild it.

**Rebuild a standby from the primary** (RMAN active duplicate):
```
DUPLICATE TARGET DATABASE FOR STANDBY FROM ACTIVE DATABASE DORECOVER SPFILE ... NOFILENAMECHECK;
```
Then re-add it to the broker configuration.

**Rebuild a standby from tape backup:** restore the standby control file, restore database, then start managed recovery. Apply the missing archivelogs from tape.

**After a primary `OPEN RESETLOGS`:** the standby must be flashed back to before the resetlogs SCN or rebuilt. Check `SELECT * FROM v$archive_gap;` and the broker status.

### 7.13 Loss of online redo logs

- Inactive group: `ALTER DATABASE CLEAR LOGFILE GROUP <n>;`
- Current/active group lost: incomplete recovery (7.3) is needed, with data loss since the last archived log.

### 7.14 Disaster recovery (site loss)

1. If the standby site is alive: fail over (7.12), repoint applications, reinstate or rebuild the old primary later.
2. If both sites are lost: restore from tape to a new site (7.2). Retrieval time of tape sets is the biggest factor in total recovery time.
3. Record the DBID, the SPFILE and control file autobackup piece names, and the Commvault restore procedure in advance (section 5).

### 7.15 Restore from Commvault on the restoration server

Current practice: a single-instance database is created on a **restoration server** and restored from Commvault. This takes **7 to 8 days**. The detailed Commvault procedure is **not yet documented**; the backup team must supply it. Questions to ask the Commvault administrator:

1. Which restore method is used: Commvault console (browse and restore) or RMAN scripts using the Commvault SBT library?
2. The exact client, instance and subclient names, and the media agent / library path.
3. Which Commvault storage policy and retention hold the full backup (1 month).
4. Throughput achieved and the number of streams. What limits it (tape, network, media agent)? Can more streams be used (RMAN parallelism is 32)?
5. How are tapes recalled from offsite, and how long does that take?
6. Does the process restore archivelogs from tape as well, and how far can it recover?
7. Who is authorised to start a restore, and what is the escalation path?

Outline of the restoration server restore (fill in the real values and test it):

1. Prepare the server: same Oracle home version and RU (19.32), ASM or filesystem space for the full size of the database, and the Commvault agent installed and registered.
2. Restore the **TDE wallet** into place first (`WALLET_ROOT/tde`), with the correct wallet version for the backup date.
3. Restore the SPFILE and control file from autobackup (`SET DBID <dbid>`), then edit parameters for single instance: `cluster_database=false`, one thread, local file and ASM paths. (Remember the control file came from the standby, section 5.)
4. `RESTORE DATABASE` using `SET NEWNAME` or `db_file_name_convert` for the new storage layout.
5. `RECOVER DATABASE UNTIL TIME ...` using archivelogs from Commvault.
6. `ALTER DATABASE OPEN RESETLOGS;`, open the PDB, and open the keystore first.
7. Validate: row counts for key tables, application login test, `v$encryption_wallet` OPEN.

Improvements to consider (since 7 to 8 days is far above the 45-minute RTO):
- **Reclaim unused space (biggest win).** Only 19 TB of 110 TB is used. Shrink or resize datafiles and drop empty ones, with tablespace by tablespace planning (move or shrink segments, then `ALTER DATABASE DATAFILE ... RESIZE`). Check the existing `oracle-asm-reclaim` scripts for this. On a Data Guard setup, resize on the primary and make sure the standby follows.
- Plan restoration server storage for the full allocated size until the space is reclaimed.
- Keep a disk-based copy of the latest backup (or a copy standby) for faster restores.
- Increase streams or media agents, and measure the restore speed with a quarterly test of one large tablespace.
- Use a delayed-apply standby or a snapshot standby for logical-error recovery.
- Enable Flashback Database (section 2).

## 8. Recovery decision guide

| Situation | First choice | Fallback |
|---|---|---|
| Primary down, standby healthy | Data Guard failover (7.12) | Restore from tape (7.2) |
| Planned maintenance | Switchover | n/a |
| Dropped or truncated table | Flashback Table / Drop (7.8) | PITR to clone + Data Pump (7.10) |
| Bad data change, recent | Flashback Table (undo) or restore from a clone (7.10) | PITR (7.3, 7.6), 7 to 8 days |
| One datafile or tablespace lost | 7.4 / 7.5 | Rebuild from standby copy |
| Block corruption | 7.11 | Restore datafile |
| Lost control file | 7.7 | 7.2 |
| Both sites lost | 7.2 / 7.14 from tape | n/a |

## 9. Open items to complete this guide

1. Confirm the archivelog chain is complete for 17 to 27 Nov (finding 1).
2. Commvault client and subclient names, SBT library parameters and the full restore procedure (section 7.15).
3. Agreed RPO values (section 2) and a decision on Flashback Database.
4. Database size is now known (110 TB allocated, 19 TB used). Still needed: actual Commvault data transferred for a level 0, the free space per tablespace, and a space-reclaim plan.
5. TDE wallet backup location and who holds the wallet password.
6. FRA size and usage on both databases.
7. Archivelog deletion policy decision (finding 6).
8. Cause of the redo volume increase (finding 3).
9. How the restoration server converts a standby control file (section 5), and the date and result of the last restore test.
10. A plan to reduce the 7 to 8 day restore time (section 7.15).
