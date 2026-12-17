# Operations: Translation Assistant on SRV25

How the site runs on the rebuilt server (Dec 2026), how to put it live, update it and
check it. The server rules in `vps-admin\DEPLOYING.md` apply: Samer runs the scripts
on the server as Administrator; nothing secret goes on a command line or into git.

## How it runs

- **IIS site `TranslationAssistant`** (translate.fancyshark.com, behind the Cloudflare
  proxy, Full (strict), `*.fancyshark.com` Cloudflare Origin Certificate):
  - the site root is the **frontend** (Next.js standalone `server.js`), app pool
    `TranslationAssistant`;
  - the application **`/api`** is the **backend** (NestJS `dist\src\main.js`), app pool
    `TranslationAssistantApi`.
- **HttpPlatformHandler** starts each Node process, gives it a port (`PORT`), restarts
  it if it stops, and runs it as its app pool. Both pools are always running and
  preloaded, so the site comes back by itself after the Sunday 04:00 restart. No PM2.
- The `web.config` files are in git (`deploy/iis/`); they hold no secrets.
- **Folders** (`C:\inetpub\www\translate`, SYSTEM and Administrators full, nothing for Users):

  | Folder | What | Extra rights |
  |---|---|---|
  | `repo\` | the git clone; builds happen here | none |
  | `releases\<date>-<commit>\` | one built copy per update (frontend + backend) | both pools read; frontend pool changes its own `frontend\.next` (Next's page cache) |
  | `current` | link to the live release (IIS points here) | |
  | `config\backend.env` | the backend settings and secrets (`ENV_FILE`) | API pool reads |
  | `config\frontend-build.env` | optional `NEXT_PUBLIC_*` build settings (not secret) | none |
  | `data\uploads\`, `data\tmp\` | uploaded files per organization; exports (deleted after download) | API pool changes |
  | `data\logs\api\`, `data\logs\web\` | Node's output (HttpPlatformHandler `stdoutLogFile`) | its own pool changes |
  | `backups\db\` | the database dump taken before each update (last 10) | none |
  | `deploy-logs\` | a log of each update run | none |

  The weekly server backup (restic, Sundays 03:00) takes `C:\inetpub\www`, where all the
  sites live (it leaves out `node_modules`, `.next`, `tmp` and logs), so uploads and
  settings are in it, and it dumps the database.
- **Database:** MariaDB on 127.0.0.1:3306, database `translation_assistant`, user
  `translation_user` (password in Bitwarden and in `config\backend.env` only).
  Migrations run when the backend starts (`DB_SYNCHRONIZE=false`).

## Go-live on the new server (once)

0. **Before:** sign in to GitHub on the server (the old tokens count as exposed).
   `C:\ProgramData\vps-backup\mariadb.cnf` must exist (`vps_backup.ps1 -Setup` made it):
   the update script backs up the database with it.
1. **Lock the folder and clone** (PowerShell as Administrator):
   ```powershell
   New-Item -ItemType Directory -Force C:\inetpub\www\translate | Out-Null
   icacls C:\inetpub\www\translate /inheritance:r /grant:r "*S-1-5-18:(OI)(CI)F" "*S-1-5-32-544:(OI)(CI)F"
   git clone https://github.com/samerc/translation-assistant C:\inetpub\www\translate\repo
   ```
2. **Set up** (folders and rights, app pools, the site and `/api`, the X-Forwarded-For
   permission, `config\backend.env` with a new `JWT_SECRET`, the https binding via
   `C:\vps-admin\sites\vps_cf_origin.ps1 -UseExisting`; installs IIS Application
   Initialization if it's missing, which `preloadEnabled` needs):
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File C:\inetpub\www\translate\repo\deploy\server-setup.ps1
   ```
3. **Paste the database password** from Bitwarden into `config\backend.env` after
   `DB_PASSWORD=` (Notepad, run as Administrator). Nothing else in it needs editing.
4. **First update** (backup, build, release, start, health check):
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File C:\inetpub\www\translate\repo\deploy\server-update.ps1
   ```
   It ends with `/api/health/ready 200, /login 200`. The first start of each part can take
   a minute or two (migrations, Defender scanning every file Node loads).
   **If it gets 502** and the logs in `data\logs\api` / `data\logs\web` show Node started
   fine, HttpPlatformHandler isn't reaching it on 127.0.0.1: remove the `HOST`
   (web.api.config) and `HOSTNAME` (web.frontend.config) lines in `deploy\iis\`, push,
   and update again (the firewall keeps the ports closed from outside either way).
5. **Check the visitor IP** (next section), then sign in.
6. **Secrets that were in the restored database** (it came from the old server):
   - change the platform admin's password, and the organization admins' (Settings →
     Security; or Team → Reset password);
   - **Mailgun:** make a new SMTP password, delete the old one, enter the new one in
     Settings → Email & Sign-ups, and send a test email;
   - Google Translate keys and Turnstile: none are set; if one is added later, make a
     new one (never the old server's);
   - sessions from the old server no longer work (new `JWT_SECRET`); to clear them too:
     ```powershell
     $bin = Split-Path ((Get-CimInstance Win32_Service | ? PathName -match 'mariadbd|mysqld').PathName -replace '^"([^"]+)".*','$1')
     & "$bin\mariadb.exe" --defaults-extra-file=C:\ProgramData\vps-backup\mariadb.cnf translation_assistant -e "DELETE FROM sessions"
     ```
   - files: the restored rows of the old test data (Word templates, passport copies, job
     files) point at the old server's folders, which are gone; re-upload or delete them.
7. **Then:** `C:\vps-admin\server\vps_warmup.ps1 -Install` (the start-up warm-up includes the
   site) and `C:\vps-admin\server\cert_check.ps1`.

## The visitor's IP

The origin also answers directly on 80/443, so a client could send any `CF-Connecting-IP`
or `X-Forwarded-For`. Two parts make the IP trustworthy:

1. **IIS** (a URL Rewrite rule in both `web.config` files) **replaces** `X-Forwarded-For`
   with the connection's real address (`REMOTE_ADDR`). Nothing the client sent survives.
   The site must allow that server variable (`server-setup.ps1` does it).
2. **The backend** (`TRUST_CLOUDFLARE=true`, `common/utils/client-ip.ts`) uses
   `CF-Connecting-IP` only when that address is one of Cloudflare's ranges; otherwise the
   connection's own address is the visitor. Rate limits, lock-outs, sessions and the
   activity log all use the result.

**Test it** after the first update. A 401 is logged with the IP the app saw:
```powershell
# on the server: the newest backend log
$log = Get-ChildItem C:\inetpub\www\translate\data\logs\api | Sort-Object LastWriteTime | Select-Object -Last 1
Select-String -Path $log.FullName -Pattern 'unread-count' | Select-Object -Last 3
```
1. **Through Cloudflare** (from your PC): open
   `https://translate.fancyshark.com/api/notifications/unread-count` in the browser (it
   answers 401). The log line must show **your public IP** (the `ip=` line of
   `https://translate.fancyshark.com/cdn-cgi/trace`), not a Cloudflare address or 127.0.0.1.
2. **Straight to the server, with fake headers** (from your PC):
   ```
   curl.exe -sk --resolve translate.fancyshark.com:443:144.91.89.20 -H "CF-Connecting-IP: 6.6.6.6" -H "X-Forwarded-For: 173.245.48.1" https://translate.fancyshark.com/api/notifications/unread-count
   ```
   The log line must show **your public IP again**, never 6.6.6.6 or 173.245.48.1.
3. **From the server itself:** `vps_warmup.ps1 -Run` or the update's health check shows
   `ip=127.0.0.1`.

If test 1 shows 127.0.0.1 for everyone, the rewrite rule doesn't reach the app: check that
`HTTP_X_FORWARDED_FOR` is allowed for the site (IIS Manager → site → URL Rewrite → View
Server Variables) and run `server-setup.ps1` again.

Optional, stricter: `scripts/iis-cloudflare-only.ps1 -SiteName TranslationAssistant`
refuses every direct connection that isn't from Cloudflare or the server itself (test 2
then gets a 403).

## Updating

You push to GitHub; Samer runs on the server, as Administrator:
```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File C:\inetpub\www\translate\repo\deploy\server-update.ps1
```
1. dumps the database to `backups\db\` (and stops if it can't);
2. pulls `main` (fast-forward only; it refuses if `repo\` has local changes);
3. builds both parts in `repo\` (`NEXT_PUBLIC_API_URL=https://translate.fancyshark.com/api`,
   plus anything in `config\frontend-build.env`). `npm ci --ignore-scripts`: no package's
   install script runs as Administrator (bcrypt and sharp ship Windows binaries);
4. puts them in a new `releases\<date>-<commit>\` with production-only `node_modules` and
   the `web.config` files;
5. stops both app pools, points `current` at the new release, starts them (new migrations
   run as the backend starts);
6. checks `/api/health/ready` and `/login` through IIS on the server;
7. keeps the last 3 releases.

Until step 5 the live site is untouched: a failed pull or build changes nothing.
**Rollback** (code only): `server-update.ps1 -Rollback` points `current` back at the
previous release. A migration the newer release ran stays; if it has to go, restore the
dump from `backups\db\` (`mariadb.exe --defaults-extra-file=... < file.sql`).

Settings changes (`config\backend.env`): recycle the API's app pool
(`Restart-WebAppPool TranslationAssistantApi`). Build settings
(`config\frontend-build.env`): run an update.

## Email (SMTP)

Password reset, invites and reminders need it. Settings → Email & Sign-ups (platform
admin): host / port / user / password / from → Save → Send test email.
- **Mailgun:** host `smtp.mailgun.org` (EU: `smtp.eu.mailgun.org`), port 587, secure
  off (STARTTLS), user = the domain's SMTP login, from e.g.
  `Translation Assistant <noreply@mg.fancyshark.com>`. The sending domain's SPF and DKIM
  records stay **DNS only** (grey cloud) in Cloudflare.
- Links in emails use `APP_BASE_URL` (`https://translate.fancyshark.com`).
- `SMTP_HOST`, `SMTP_PORT`, `SMTP_SECURE`, `SMTP_USER`, `SMTP_PASS`, `SMTP_FROM` in
  `config\backend.env` would override the Settings values (not used).
- Without email, an admin can still unlock someone: Team → Reset password (one-time
  temporary password).

## Sentry (off until a DSN is set)

- Backend: `SENTRY_DSN=` in `config\backend.env`, then recycle the API pool.
- Frontend: `NEXT_PUBLIC_SENTRY_DSN=` in `config\frontend-build.env`, then run an update
  (it's baked into the build).

## Cloudflare

- DNS: `translate` proxied (orange cloud). SSL/TLS: **Full (strict)** for this hostname,
  with the `*.fancyshark.com` Cloudflare Origin Certificate on the https binding (SNI).
- **Always Use HTTPS** at Cloudflare; IIS also redirects http → https.

## CI

- `.github/workflows/ci.yml` runs on PRs and pushes to `main`: backend build, unit and
  security tests; the cross-tenant suite against MariaDB; the frontend build.
- Dependabot opens weekly grouped minor/patch PRs and separate majors.

## Quick reference

- Server **SRV25**, Tailscale `100.125.121.13`; RDP and SSH only over Tailscale.
- **Node** `C:\Program Files\nodejs\node.exe` (≥ 22.12; the server has 26.x). The
  web.config files point at that path.
- Health: `GET /api/health` (alive), `GET /api/health/ready` (database too).
- Logs: `data\logs\api\`, `data\logs\web\` (Node output), `deploy-logs\` (updates).
- Restart one part: `Restart-WebAppPool TranslationAssistantApi` (backend) or
  `Restart-WebAppPool TranslationAssistant` (frontend).
- Command lines are logged on this server: never put a password or token on one.
