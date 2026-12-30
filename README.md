# HerdBackup 2.0 — site-folder edition

**Read UPGRADE.md first** for migration, destination layout, web-access checks and fallback rules. That guide supersedes any central-only archive-layout/retention guidance in this general reference.
Portable, database-only backup utility for Windows Laravel Herd Pro WordPress sites.
No service, no binary logs, no MySQL configuration changes, no additional packages.

## Quick start
1. Extract the entire ZIP to a permanent directory, e.g. `%USERPROFILE%\Tools\HerdBackup`, outside your Herd website folders. Do not run from inside the ZIP.
2. If Windows marks downloaded scripts as blocked, right-click the ZIP, choose Properties > Unblock before extracting, or use PowerShell from the extracted folder: `Get-ChildItem -File | Unblock-File`. Inspect the source before unblocking. The launchers use process-only RemoteSigned, not a machine policy change.
3. Start Herd and the MySQL service. Run **Run Self Tests.bat** (optional but strongly recommended). No database changes occur.
4. Double-click **Backup Now.bat**. Every configured WordPressValetDriver site is discovered using `herd sites --json`. Verify each site shows a saved ZIP or an unchanged/verified ZIP, and no errors.
5. Double-click **Open Backups.bat**. Open a sample ZIP and confirm it contains database.sql.
6. Run **Backup Now.bat** a second time without changes. Normally it should report unchanged. Background WordPress activity or volatile dump contents can legitimately cause new archives.
7. Double-click **Install Schedule.bat**. Default is 18:00 local time every day. No admin elevation should be necessary; your local Task Scheduler policies may require it. Keep the package in the same location, or reinstall the schedule after moving it.

The task operates under YOUR Windows account (interactive, limited privileges), not SYSTEM. Herd and MySQL must be available. It can run while the desktop is locked, not when you are signed out. Windows StartWhenAvailable requests catch-up after missed scheduled starts; timing depends on Windows and user availability. Failure retries: twice at 15-minute intervals. It does not wake the computer. A task has a 20-hour ceiling. Manual and scheduled runs share the backup root's exclusive lock; parallel runs refuse to proceed (exit 2).

## Launchers
- Backup Now: dump all discovered WordPress databases, store only changed SQL.
- Force Backup: dump and store all supported sites even if unchanged.
- View Status: scheduler summary, existing archives per site, last 40 log lines.
- Open Backups: offers a numbered list of site and legacy/fallback folders.
- Install Schedule: register/update the daily schedule (same user).
- Remove Schedule: unregister only, leaving all data intact.
- Migrate Existing Backups: copies and verifies legacy archives into safe site folders without removing originals. Also performs the usual database check.
- Run Self Tests: isolated checks of scripts, config parsing, hashing, ZIP verification and retention. Does not touch real backups.

## Settings (config.json)
| Key | Default | Meaning |
|---|---|---|
| BackupRoot | %LOCALAPPDATA%\HerdBackup | A dedicated private local folder; absolute, environment-variable or package-relative path |
| DailyTime | 18:00 | 24-hour local time; rerun Install Schedule after changing |
| RetentionDays | 14 | Prune older superseded archives after successful backup/check |
| DefaultPort | 3306 | Only used when DB_HOST omits a port; explicitly set 3307 if PHP is configured to use 3307 by default |
| DumpTimeoutMinutes | 60 | Maximum time for each mysqldump process |
| HerdCommand | empty | Auto-find herd on PATH or standard per-user location; optional full path to Herd CLI |
| MySqlDumpPath | empty | Auto-find from mysqld.exe matching site's port, or a single bundled client; optional full path to mysqldump.exe |

A WordPress DB_HOST value of 127.0.0.1:3307 overrides DefaultPort automatically. Both 3307 and other explicit ports are supported. Never include passwords in config.json.

BackupRoot must be a new/empty dedicated folder or an existing HerdBackup root. It cannot overlap any listed site directory and cannot contain a junction/symlink (including ancestors). The default central working root uses the private local Windows profile, not the web roots. Site archives are stored in each site directory’s .backups folder subject to mandatory access probes (see UPGRADE.md). Do not choose a directory exposed by another web server or share; path checks cannot identify every possible web-server alias. The script applies a restricted Windows ACL to dedicated output directories (current user + SYSTEM). Use a local NTFS volume. SQL archives are **not encrypted**. If moving between accounts, copy into a fresh private root with ordinary file-copy permissions, not preserved foreign ACLs. Use BitLocker or other storage encryption if appropriate.

## Archive layout
    Herd\stacklesswoo\.backups\
      .gitignore
      .herdbackup-site
      20261230T180000000Z-<64-character-SHA256>.zip
    Herd\test1\.backups\
      ...
    %LOCALAPPDATA%\HerdBackup\
      .herdbackup-root
      Backups\site-stacklesswoo\  (legacy / fallback)
      Logs\
      .work\
      .run.lock

Every archive contains one database.sql including CREATE DATABASE and USE statements. The name encodes the UTC backup timestamp and SHA-256 of the exact uncompressed SQL. No separate state database is required. Site storage is determined by the actual Herd site path, with a mandatory local web-access check; a failed check keeps backups in the private central fallback and flags failure for review. Active sites with successful checks prune superseded site-folder files strictly older than 14 days, preserving the verified current ZIP indefinitely, even if older than 14 days. Failed sites, removed sites, legacy archives and fallback histories are not pruned. Logs are not automatically pruned. See UPGRADE.md for security and migration details.

## Change detection and safety
- Dumps all user tables and schema for each selected database with routines, events and triggers. System database names are rejected. The client uses single-transaction, quick streaming, primary-key ordering where available, no changing dump completion timestamp, GTID purged output disabled, and direct byte output via --result-file.
- Hashes the SQL; on a match with the newest named archive, decompresses and verifies that archive's SHA-256 before skipping. For changed or force runs, creates a ZIP on the same filesystem at a unique temporary path, verifies its decompressed contents against the hash, then atomically renames. The prior archive is never overwritten.
- ZIP files and their names are the portable state. A missing/invalid latest archive results in a fresh backup; no separate checkpoint file can become stale.
- Uses a temporary MySQL option file in a private ACL-restricted work directory, not a password on the command line. Login paths and inherited MYSQL_PWD are disabled. No raw client stderr or passwords written to logs. Temporary credentials/SQL are deleted after use; crash leftovers remain private and are removed on the next locked run. File deletion is not secure erasure.
- A bytewise dump hash is not a perfect logical change detector. Tables without stable keys, server/dump-version changes, or background WordPress actions may produce different output despite no deliberate edits. A daily check still reads every database. Changes between checks that are reverted before the next dump are not captured. No point-in-time recovery.
- Single-transaction consistency applies to InnoDB; nontransactional tables and concurrent schema changes may be inconsistent. Avoid editing schemas during backups. MySQL privileges must permit dumping tables/views, triggers, routines and events; a failure is reported, not silently omitted. ZIP hash verification checks bytes, not whether SQL imports successfully.

## WordPress config support
Reads plain PHP literal define('DB_NAME', ...), DB_USER, DB_PASSWORD and DB_HOST, without executing PHP. Supports common single- and double-quoted literals, escaped quotes, standard single-quote escapes, and empty passwords. Comments are ignored. Looks in the site root, public subfolder, or one directory above a site root containing wp-load.php. Does not recursively scan the disk. Dynamic environment variables, concatenated values, include-based or conditional configurations are unsupported; this is a conservative literal scanner, not a PHP interpreter, and cannot establish runtime conditions. Check the reported backups correspond to the intended database before relying on them. Local TCP only: localhost, 127.0.0.1, [::1] and optional port. Sockets, remote hosts and other drivers are outside scope. Some unusual WordPress layouts require adaptation.

## Restore and test
This tool backs up the database only. It does **not** back up uploads, plugins, themes, wp-config.php or files, or MySQL server users/grants. Keep separate file backups and at least one backup copy on another drive/cloud service. A software backup on the same disk is not protection against disk loss.

For a safe restoration drill, use a disposable independent MySQL instance, with no valuable database of the same name. Extract database.sql from the ZIP, open it in a SQL client, and import it into that instance. Dumps contain the original database name, CREATE DATABASE/USE, DROP TABLE, and potentially routines/events. Do NOT import directly into an active site unless you intentionally want to replace data and have backed it up first. Disable event scheduling on disposable instances as appropriate. Check WordPress tables and representative data. The tool does not automate restoration or execute the dump.

## Troubleshooting
- Herd CLI missing: test herd sites --json in a fresh PowerShell. Set HerdCommand if needed.
- No sites: confirm Herd JSON lists WordPressValetDriver. Other drivers are intentionally ignored.
- MySQL client not found: start the MySQL service. The script checks active mysqld processes for --port and uses their sibling mysqldump.exe, then checks the standard Herd client directory. Multiple ambiguous versions require MySqlDumpPath.
- MySQL dump error: start Herd/MySQL, check DB_HOST/port, credentials, and privileges. Client errors are intentionally limited to exit/error codes to avoid leaking sensitive SQL. An unavailable Herd discovery or invalid root may fail before a log can be opened; manual console output or scheduled task result then shows failure.
- Exit 0: all discovered supported sites checked successfully; exit 1: failure, central fallback, or no supported sites; exit 2: another run/lock unavailable. A failed site retains its backups.
- If schedule installation reports access denied, check Windows Task Scheduler permissions. Do not run the task as SYSTEM; it needs your user's Herd configuration.
- If reinstalled or moved: copy the program folder to its new permanent path, reinstall the schedule, and copy each site folder including its .backups and the central backup root (including marker and legacy Backups) if desired. No hardcoded service ID or version. If binary logging was previously enabled for this project, it is unnecessary; optionally revert that change yourself if safe.

## Testing and compatibility
Target: Windows 10/11, built-in Windows PowerShell 5.1, Laravel Herd Pro, modern Oracle MySQL client (including intended 9.7.4). MySQL-specific flags are not promised compatible with MariaDB. The included tests require no live database. The original engine was live-tested by the user against MySQL 9.7.4 after correcting an unsupported option. This site-folder edition has been authored and structurally checked on a non-Windows environment with no PowerShell or Herd runtime; new tests, ACL behavior, HTTP guards, migration, Task Scheduler and live restores have not been executed here. Run the included tests and first manual backups before enabling the schedule. Treat this as a first release.

References:
- https://dev.mysql.com/doc/refman/9.7/en/mysqldump.html
- https://dev.mysql.com/doc/refman/9.7/en/option-file-options.html
- https://learn.microsoft.com/powershell/module/scheduledtasks/new-scheduledtasksettingsset
