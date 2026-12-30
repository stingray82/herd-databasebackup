# HerdBackup 2.0 — site-folder edition

## Upgrade from v1
1. Extract the whole package into a new permanent folder or replace the program files in the previous folder. Keep your old config.json if you changed settings; the schema is unchanged.
2. Close any previously running backups. If the old version has a scheduled task, run Remove Schedule.bat first. Both versions share the same per-account scheduled task name and central backup root lock.
3. Run Run Self Tests.bat. It tests the original backup logic and new site-folder logic (mocked HTTP responses; not a live server test).
4. Run Migrate Existing Backups.bat if you want previous history copied into the new site directories. It verifies each ZIP against its filename hash, copies it atomically, verifies the new ZIP, and keeps the original. It also checks for changed databases. Current successful site retention still applies to copied files older than 14 days, but the original central copies stay intact.
5. Alternatively, run Backup Now.bat for fresh site-folder backups. The older central archives remain in place.
6. Run Open Backups.bat, select a site, and verify the destination. Check the logs for Web access probe passed and Site-folder fallback: 0.
7. Repeat Backup Now.bat to verify unchanged databases are skipped; edit one site and verify selective backup. Restore a sample backup on a disposable MySQL instance.
8. Run Install Schedule.bat again to update/re-enable the daily task using the new location. No MySQL changes are needed.

## New default layout
    C:\Users\YourName\Herd\stacklesswoo\
        wp-config.php
        wp-content\
        .backups\
            .gitignore
            .herdbackup-site
            20261230T121216661Z-<sha256>.zip
    C:\Users\YourName\Herd\test1\
        .backups\
            ...
    %LOCALAPPDATA%\HerdBackup\
        Logs\
        .work\
        .run.lock
        Backups\site-stacklesswoo\  (legacy or emergency fallback only)

The site path comes directly from Herd, not a hardcoded folder. Backups follow the project when its folder is moved. Site rename does not change the backup folder. Multiple site names referring to the same directory, non-local URLs, nested site paths and reparse points are rejected for in-site storage rather than silently mixing archives.

## IMPORTANT: web and Git exposure
Plain ZIP files contain sensitive WordPress database contents, including password hashes and potentially API credentials. A dot-prefixed name alone is not protection. HerdBackup creates only a dedicated .backups folder and does not edit Herd/Nginx, WordPress, or the project's root .gitignore. It restricts the folder ACL to your Windows account and SYSTEM, and creates an internal .gitignore that excludes all contents except itself. Git ignore does not prevent force-adding files, nor protect files already tracked.

Before writing sensitive data, every run creates harmless dummy .zip and .zip.partial files and requests their exact URLs plus the directory URL. The default configured Herd URL must resolve only to loopback; HTTP must block each probe (403/404), or redirect exactly to the corresponding same-host HTTPS URL that blocks it. HTTPS is also checked for secured sites. No proxy, external redirects or TLS validation bypass are allowed. Unsecured sites are checked on HTTP (and HTTPS if HTTP redirects there). The dummy files are removed. If an error, successful HTTP response, unexpected redirect, or disallowed folder is found, it logs a warning and uses central private fallback storage, returning exit 1 to flag the issue. Existing site archives, if any, are not moved or deleted on failure: inspect their exposure immediately. Central fallback and legacy archives are deliberately not pruned automatically; site-folder archives retain the normal 14-day policy on successful runs.

These probes are a useful guard, NOT a security guarantee. They check the configured local host/protocol at the time of the run, not every server alias, URL encoding, plugin endpoint, alternate protocol, later configuration change, or Git history. Herd must continue denying access to .backups. Never deploy or publish .backups, upload them with the site, or expose them through a tunnel or file-sharing plugin. For exposed/shared sites, retain central private storage instead. Encrypt your disk/storage and keep a separate backup copy; a site folder on the same disk is not disaster recovery.

If you see central fallback, verify local DNS and trusted Herd HTTPS certificates, and check that all three URL probes return 403/404 (HTTP may redirect directly to secured HTTPS). Do not bypass the security check. Keep older backups centrally until safe per-site storage is verified.

## Compatibility and validation
The MySQL option --connect-timeout=15 was removed; this matches the correction already tested successfully against your MySQL 9.7.4 instance. The remaining v1 dump/hash logic is preserved. The new PowerShell code, site-directory ACLs, actual HTTP probes, migration and Task Scheduler still need to be tested on your Windows Herd machine. The included self-tests mock HTTP and do not prove Herd is blocking the URLs.
