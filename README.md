# Oracle
A collection of oracle database administration scripts for day-to-day DBA activities,troubleshooting,monitoring,performance analysis,DataGuard,RAC,ASM,Exadata and Automation

This repository is intended to serve as a practical reference for oracle DBAs,production support engineers and database administrators who need ready-to-use SQL and Sheel scripts for common Oracle administration tasks.

Performance troubleshooting scripts

## Exadata

- [Exadata performance tuning guide](Exadata_Performance_Tuning_Guide.md): reading execution plans and SQL Monitor, join methods, smart scan and bloom filters, PX distribution, statistics, hints and a worked case study
- [Exadata X9M-2 storage guide](Exadata_X9M2_Storage_Guide.md): every storage component, flash cache, WriteBack vs WriteThrough, PMEM, read/write paths, LGWR redo writes and Flash/PMEM log
- [`x9m2_disk.sql`](x9m2_disk.sql): ASM diskgroup to physical disk topology with LUN, flash and grid disk cache settings
