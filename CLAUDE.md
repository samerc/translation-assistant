# Translation Assistant

## Project Overview
Multi-tenant web application for translators and translation offices. Two core modules:
1. **Freelance Job Management** — clients, contacts, jobs, invoicing, calendar, reporting
2. **Document Translation** — template-based system with document designer and Word export

Each **organization (tenant)** has its own users, clients, jobs, documents, templates, invoices and settings. A **platform admin** (no tenant) creates/approves/suspends organizations and manages platform settings, but never sees organization data. See **Multi-tenancy** below.

## Multi-tenancy
- **Model**: `Tenant` (name, status `pending|active|suspended`, source `platform|signup`, `plan` reserved for pricing). `tenant_id` (NOT NULL) on clients, jobs, documents, invoices, templates, freeform_job_types, invite_tokens, tenant_settings; nullable on users (NULL = platform admin), roles (NULL = platform role), job_statuses (NULL = platform default), languages and label_options (NULL = global list; tenant-owned rows are reserved for a later "add your own" feature). Child tables (emails, line items, field values, payments…) belong to their parent — every child endpoint checks the parent first.
- **Every query is scoped**: services take an `Actor` (`common/tenancy/actor.ts`: `{ userId, tenantId, isAdmin, seesAll, seesPrices, permissions }`, `@CurrentActor()`, `actorOf(user)`, `can(actor, 'jobs:update')`). `verifyClientAccess/verifyJobAccess/verifyDocumentAccess/verifyInvoiceAccess` and `JobAccessGuard` check the tenant first for everyone (admins included) — another tenant's id answers **404**, never 403. Lists, search, reports, calendar add `tenant_id = :tenantId`. Referenced ids (client, contact, template, language, assigned user, linked job/file, clone source) must be in the caller's tenant (global languages allowed). `isAdmin` means the tenant's Admin (team, settings, roles — `isAdminRole()`: the built-in, locked Admin row). `seesAll` = sees every job and client **in their tenant** (Admin, or a role with `jobScope: 'all'`, e.g. Accounting) — used for every data-scope check (lists, search, reports, calendar, `verify*Access`, `JobAccessGuard`); what they may *do* is still their permissions.
- **Safety net**: `TenantIsolationSubscriber` (TypeORM `afterLoad`) throws 404 + logs `[TENANT_ISOLATION_VIOLATION]` if an entity with another tenant's `tenantId` is loaded during a tenant request. The request tenant lives in AsyncLocalStorage (`tenant-context.ts`): opened by `TenantContextMiddleware` (Nest module middleware, after body parsers), bound by `JwtStrategy` / `actorForFileToken`. Not covered: raw/aggregate queries and partial selects without tenantId — scope those explicitly. Cron jobs and platform/public requests have no tenant bound.
- **Platform admin**: role `Platform Admin`, `tenantId` NULL, permissions `platform:*` + notifications read/update only — so every tenant endpoint 403s for it (`PermissionsGuard`; `actorOf` also refuses). `/api/platform/*` is guarded by `PlatformAdminGuard` (role name + no tenant). It sees organizations' user accounts (names/emails/roles) to help with lockouts, never business data.
- **Roles** (`roles/roles.service.ts`): platform rows (`tenantId` NULL) = built-ins Admin / Translator / Viewer / Platform Admin (`isBuiltIn`: name fixed, not deletable) + **defaults** the platform admin adds (e.g. Accounting, `/platform/roles`). An organization sees the platform roles it hasn't customized + its customized copies (`overridesRoleId` → the default; created on its first edit, its users and pending invites move to the copy; **reset** moves them back and drops the copy) + its own roles (`/roles`, Admin). Platform edits reach every organization that didn't customize. Each role: permissions on `GRANTABLE_RESOURCES` (clients, jobs, documents, templates, invoices, reports, calendar × read/create/update/delete; any right adds read; `ALWAYS_GRANTED` settings:read + notifications added server-side; job files follow Jobs), `jobScope` (`all` | `assigned`), `seesPrices`. **Admin and Platform Admin are locked** (seed sets them every boot); Translator/Viewer are seeded only when missing. Names unique per organization (case-insensitive), built-in names reserved. A role in use (people or pending invites) can't be deleted. Only an organization's roles can be given (`assertAssignable`; never Platform Admin or another organization's). Default invite role = the organization's Translator
- **Per tenant**: `TenantSettings` (the organization's one business identity on invoices — name, address, logo, tax number, payment details, default invoice notes — plus currency, date format, invoice prefix, upload limits, whether Translators see prices, Google Translate key — each tenant pays its own, no platform fallback); job/invoice numbering (`UQ_jobs_tenant_number`, `UQ_invoices_tenant_number`; each starts at JOB-0001/INV-0001, serialized by `lockTenantSettings()` on the tenant's settings row); uploads in `<DATA_DIR>/uploads/<tenantId>/{jobs,passports,templates}` (`tenantDiskStorage()`, `common/utils/data-dir.ts`); upload limits read via the request tenant in `FileValidationPipe`.
- **Status**: pending (sign-up awaiting approval) / suspended → login refused with a clear message, `JwtStrategy` rejects existing access tokens, refresh refused; suspending revokes all its sessions.
- **Sign-up** (`/signup`, public): `POST /auth/signup` creates a pending tenant + its Admin (email unverified) and emails a 24 h link (`EmailVerificationToken`); same answer for an already-registered email (that address gets an "you already have an account" mail). `POST /auth/verify-email` → platform admins get an in-app `tenant_signup` notification + email; approval → the admin is emailed. Turnstile bot check when `TURNSTILE_SECRET_KEY`/`TURNSTILE_SITE_KEY` are set (site key served by `GET /auth/signup-status`); throttled 5/h per IP; honeypot. Platform settings `signupsEnabled` switch. Unconfirmed sign-ups are deleted after 7 days (`SignupCleanupScheduler`, 03:30). Non-production returns the verification token (like password reset).
- **Deletion** (`platform/tenant-deletion.service.ts`): the organization's Admin only *requests* it (`POST /organization/deletion-request`: typed org name + password + optional reason; withdraw with `DELETE`) → platform admins get a `tenant_deletion_request` notification + email. The platform admin approves (`POST /platform/tenants/:id/delete`, also without a request) or declines (`/decline-deletion`, emails the requester). Approve: **empty** (no clients/jobs/documents/invoices/templates — users don't count) → purged at once; otherwise status **`closing`** (login refused, sessions revoked, admins emailed) with `deleteAfter` = now + `AppSettings.deletionGraceDays` (default 30, 1–365, Settings → Email & Sign-ups); `/restore` → active, `/purge` → now. `TenantPurgeScheduler` (03:45) purges due ones. Purge deletes rows in FK-safe order (invoices → documents → jobs → templates → clients → tenant lists → invites → users + their tokens/sessions/notifications → settings → tenant), then `<DATA_DIR>/uploads/<tenantId>`. The platform admin sees only `dataCounts`, never records. Pending sign-ups are rejected, not deleted. **Billing (later)**: a request doesn't stop billing; approval (→ closing) cancels/doesn't renew; restore resumes.
- **Invites carry an optional first/last name** (`InviteToken.firstName/lastName`; all three invite forms). `POST /auth/invite-details {token}` (public, 20/min) returns email, names, organization and role for a usable invite; `/register` shows the organization, locks the email (server still enforces the match) and pre-fills the editable names.
- **Tests**: `node scripts/test-tenancy.mjs` (live, ~400 checks: every endpoint with another tenant's ids, lists/search/reports, cross-references, roles, platform boundaries, per-tenant settings/limits, file tokens, suspension, sign-up/approval, invite pre-fill + pending invites list/resend/cancel, organization logo/identity/date format, deletion request/decline/approve/restore/purge, job assignment + `myAccess`, translator price hiding, marking Word fields on the page, activity log, custom roles, job statuses) — runs in CI against MariaDB (`tenancy` job).

## Tech Stack
- **Runtime:** Node ≥ 22.12 (backend `engines`). NestJS 12 packages are ESM-only; the backend compiles to CommonJS and loads them via native `require(esm)`. Jest needs `--experimental-vm-modules` for the same, so `npm test`/`test:e2e` invoke jest through `node` with that flag.
- **Backend:** NestJS 12 (TypeScript 6) — `./backend/`
- **Frontend:** React 19 + Next.js 16 — `./frontend/`
- **Database:** MariaDB (Docker, or local WAMP MariaDB on 3306)
- **ORM:** TypeORM 1.x — find options use object syntax (`relations: { role: { permissions: true } }`, never string arrays); `loadRelationCountAndMap` is gone, use `attachRelationCount()` (`common/utils/relation-count.ts`); null/undefined in find `where` throws
- **Auth:** JWT + refresh tokens, RBAC
- **File uploads:** Local disk, validated by magic bytes (no image compression)
- **Word export:** `docx` npm library
- **Email:** nodemailer via `MailService` (`mail/mail.service.ts`): every message uses one inline-styled layout (`emailLayout`; `heading`/`para`/`button` helpers — buttons also spell out the link) plus a generated plain-text part (`toPlainText`). User text always through `escapeHtml`. Invoice emails come from the organization's name, Reply-To the sender, with amount due, due date and payment details; deletion scheduled/declined mails are Reply-To the platform admin who acted
- **PDF export:** `pdfkit` library (invoice export). Text goes through `PdfText` (`invoices/pdf-text.ts`): embedded Noto Sans + Noto Sans Arabic (npm `@expo-google-fonts/*`, OFL), own line wrapping, and Unicode bidi via `bidi-js` — each line is drawn as direction runs on one alphabetic baseline (fontkit shapes Arabic but does no bidi, and pdfkit wrapping drops spaces between Arabic words). Never use `doc.text` / Helvetica directly for user data. Rows are measured, pages break with a repeated table header, totals stay together, page numbers when >1 page. Not covered: CJK, Hebrew, Thai, Devanagari; `→`-style symbols missing from Noto Sans
- **Translation helper:** Google Cloud Translation API. Key set per organization by its admin in Settings > General (`TenantSettings.googleTranslateApiKey`, never returned — only `googleTranslateKeySet`); no platform-wide fallback (each organization pays its own). No key → `POST /translate` is a 503 (never fake text); Google errors/timeouts are 502/504. `GET /translate/status` drives the document page's "not set up" banner
- **Charts:** `recharts` (reporting page)
- **Scheduling:** `@nestjs/schedule` (notification cron jobs)
- **Containerization:** Docker + Docker Compose

## Project Structure
```
translation-assistant/
├── backend/              # NestJS API
│   ├── src/
│   │   ├── modules/      # Feature modules (auth, users, clients, jobs, etc.)
│   │   ├── common/       # Guards, decorators, pipes, filters
│   │   └── config/       # Configuration
│   └── test/
├── frontend/             # Next.js web app
│   ├── src/
│   │   ├── app/          # Next.js app router pages
│   │   ├── components/   # Reusable UI components
│   │   ├── lib/          # Utilities, API client, hooks
│   │   └── styles/       # Global styles, theme
│   └── public/
├── deploy/               # server-setup.ps1 (once), server-update.ps1 (each update), iis/ web.config files
├── docs/                 # OPS.md (how it runs on the server, go-live, updates), design/ (original design spec + palettes)
├── scripts/              # test-integration.sh, test-tenancy.mjs, iis-cloudflare-only.ps1 (optional)
├── docker-compose.yml    # MariaDB + app services
└── CLAUDE.md
```

## Commands
- `npm run dev` — Start both backend + frontend (from project root)
- `cd backend && npm run start:dev` — Start backend only (port 3005)
- `cd frontend && npm run dev` — Start frontend only (port 3080)
- `docker compose up -d` — Start MariaDB
- `docker compose down` — Stop all containers
- `cd backend && npm test` — unit tests; `npm run test:e2e` — DB-free security e2e suite (both run in CI)
- `bash scripts/test-integration.sh` — live integration suite (~172 checks; needs backend on :3005 + frontend on :3080 + a scratch DB; creates its own organization as the platform admin, then runs as that organization's admin)
- `node scripts/test-tenancy.mjs` — live cross-tenant isolation suite (~400 checks, incl. template wizard API; backend on :3005, non-production, scratch DB; also in CI)

## Dependencies
- Dependabot (`.github/dependabot.yml`): weekly grouped minor/patch per app, majors as separate PRs. TypeScript 7 majors ignored (no JS API; ts-jest/typescript-eslint unsupported).
- `multer` pinned to a patched version via `overrides` in `backend/package.json` (platform-express pins an older one) — drop when Nest catches up.

## Auth
- JWT access tokens (15 min TTL, returned in body, kept **in memory only** — never localStorage; `setAccessToken()` in `lib/api.ts`) + refresh tokens (7 days). Every page load / new tab gets a new access token from the refresh cookie (`restoreSession()`); localStorage only holds a non-secret `ta-signed-in` hint so anonymous visitors don't refresh. A refused refresh (401/403) signs out; a passing failure (offline, 5xx, 429) is retried twice and keeps the hint
- **Refresh token delivered as an httpOnly, SameSite=Strict cookie** (`refresh_token`, path `/api/auth`, `secure` in prod) — never exposed in the response body. Requires `cookie-parser` (wired in `main.ts`) and CORS `credentials: true`.
- Refresh token rotation (SHA-256 hash in `Session`). **Reuse detection**: a session keeps `previousRefreshTokenHash`; presenting an already-rotated token revokes that session (thief and user both have to log in again)
- A session's IP / user-agent changing on refresh is logged (`SESSION_FINGERPRINT_CHANGE`) and recorded, **not** revoked — Wi-Fi↔mobile, Cloudflare edge changes and browser updates are normal
- **Session tracking**: each login/refresh records a `Session` (IP, user-agent, lastUsed). Users can list active sessions (`GET /auth/sessions`, the caller's own marked `current`), revoke one (`DELETE /auth/sessions/:id`), or `logout-everywhere` (revokes all + clears cookie). Password reset and password change revoke all sessions (the change-password modal then signs the user out). Refresh JWTs carry a random `jti`, so concurrent logins never share a session hash.
- **Real client IP behind Cloudflare**: with `TRUST_CLOUDFLARE=true` (prod), `cloudflareClientIpMiddleware` (`common/utils/client-ip.ts`) sets `req.ip` from `CF-Connecting-IP` — only when the TCP peer is loopback (IIS) **and** the last `X-Forwarded-For` hop is a Cloudflare range, so a direct hit on the origin can't spoof it. Everything (throttler, lockout, sessions) reads `req.ip`
- **Admin password reset**: `POST /users/:id/reset-password` (`@AdminOnly`, not self, 10/hr) returns a one-time temporary password, sets `mustChangePassword`, revokes the user's sessions — the fallback when email reset isn't available
- **Password reset flow**: `forgot-password` → `verify-reset-token` → `reset-password`. Tokens are 32-byte random, single-use, 30-min expiry (`PasswordResetToken`). No email service yet — in **non-production** the token is returned in the response for testing; in production only a generic message is returned (see `requestPasswordReset` TODO to wire email).
- Seeded **platform admin**: `ADMIN_INITIAL_EMAIL` / `ADMIN_INITIAL_PASSWORD` (defaults `admin@translation-assistant.com` / `admin123!` with `mustChangePassword` — banner until changed). Seeded when no platform admin exists. First run also seeds global en/ar/fr languages and label options. No organization is seeded; the dashboard shows organization admins a Getting started checklist
- Roles (see Multi-tenancy): Admin (everything in its organization, locked), Translator (create/read/update on clients/jobs/documents/calendar, **read-only templates** — shared by the organization's documents — assigned jobs only), Viewer (read-only, assigned jobs only), custom roles, Platform Admin (`platform:*`, locked)
- RBAC uses `@RequirePermissions('resource:action')` decorator + `PermissionsGuard`
- **`@AdminOnly()` + `AdminGuard`**: hard check for the built-in Admin role (`isAdminRole`) on top of RBAC for privilege-sensitive tenant endpoints (users, invites, settings writes). Platform endpoints use `PlatformAdminGuard` instead
- Roles: organization Admins manage their organization's roles (`/api/roles`), the platform admin the defaults (`/api/platform/roles`); every change is in the activity log
- `JwtStrategy` accepts only `type: 'access'` tokens — refresh and file-access tokens (same secret; file tokens travel in URLs) are refused as API bearers
- Joining an organization is by invite: its admin (`POST /api/auth/invite`) or the platform admin (`POST /api/platform/tenants/:id/invite`, default role Admin). New organizations come from the platform admin (`POST /api/platform/tenants` — invites the first admin) or public sign-up (approval required)
- Invite tokens are email-bound (case-insensitive), one-time use, 7-day expiry, and carry the tenant. The role is resolved when the invite is created (tenant roles only): none picked = Translator; an unknown role id is a 400 then, not at registration. Registering is refused once the organization isn't active

## Security
- All IDs are UUIDs (not sequential integers) — prevents enumeration
- JWT secret required via env var in production (crashes on startup if missing)
- Password complexity enforced: uppercase, lowercase, number, special character required
- Job access control: `JobAccessGuard` checks user assignment, admins bypass. `GET /jobs/:id` and `GET /documents/:id` carry `myAccess` (`edit` | `view`) so the UI offers only what the caller may do (view-only assignees: no Save, status, Edit, uploads)
- **Price visibility per role** (`Role.seesPrices`, default on; Team › Roles — was the `translatorsSeePrices` setting, moved into each organization's Translator copy by the `CustomRoles` migration): when off, `HidePricesInterceptor` (`common/tenancy/hide-prices.interceptor.ts`, on the jobs/templates/documents/search controllers + `GET /settings/freeform-job-types`) strips every money field (`PRICE_KEYS`) from that role's responses; their writes can't set prices either — new line items take the list price (`JobsService.applyListPrices`: template, else the freeform type with that name/description, else 0), `finalPrice`/payment fields and line-item price edits are dropped, sorting by price is ignored. Admin always sees prices. The profile carries `tenant.pricesHidden` and `role.seesAllJobs` for the UI
- View-only users blocked from write operations on jobs, documents and invoices (`verifyJobAccess`/`verifyDocumentAccess`/`verifyInvoiceAccess` take a `'view' | 'edit'` level — pass `'edit'` on every write)
- `User.password` and `User.refreshToken` are `select: false` — never returned by any query (JobUser.user is eager). Code that needs the hash selects it explicitly (`loadPasswordHash`, `changePassword`)
- Emailing an invoice needs `invoices:update` + edit access, rate-limited to 10/hour (it sends branded mail to any address)
- Settings responses never include `smtpPass` (platform settings → `smtpPassSet`) or `googleTranslateApiKey` / `tenantId` (tenant settings → `googleTranslateKeySet`, admins)
- Download headers go through `contentDisposition()` (`common/utils/content-disposition.ts`): ASCII `filename` + RFC 5987 `filename*`, exposed via CORS `exposedHeaders`; document exports download as `JOB-0001 Template name.docx`
- Non-admin job list filtered to only assigned jobs (innerJoin on job_users); admins filter with `?assignee=<userId>|me|none`
- ALL document endpoints verify job access via `verifyDocumentAccess()`/`verifyJobAccess()`
- ALL invoice endpoints verify access via `verifyInvoiceAccess()` (creator or linked job access)
- Document clone validates access to both source and target jobs
- Document search-for-clone filtered by user's accessible jobs
- File linking validates access to source job
- File uploads validated against allowed types and max size; multer hard cap `UPLOAD_HARD_LIMIT_BYTES` (100 MB) on disk uploads
- `UploadCleanupInterceptor` (global) deletes multer disk uploads whenever the request fails — rejected/unauthorized uploads never stay on disk
- Filenames sanitized in Content-Disposition headers (`replace(/[^\w.\-]/g, '_')`)
- JWT token for file viewing passed via query param (not stored in URLs)
- Pagination limits enforced server-side (max 100)
- Deletes blocked by a non-cascading FK are refused up front with a clear 400 (no generic FK error): client with jobs or invoices, job on an invoice, template used by documents, template field with document values
- Job creation validates all referenced entities (client, language, template) exist
- Job user assignment validates user exists before creating assignment
- Invoice creation requires at least 1 line item; due date ≥ issue date
- **A job is billed once**: a job can't be linked on a second invoice unless the other is cancelled (create, edit, and reviving a cancelled invoice). Checked inside the `app_settings` lock, so concurrent invoices can't both pass
- Search terms are LIKE-escaped with `likeContains()` (`common/utils/like.ts`) — `%`/`_` match literally. Use it for every `LIKE` built from input
- Request bodies over 1 MB → 413; deletes blocked by an FK the service doesn't pre-check → 409 with a "still used by other records" message (`GlobalExceptionFilter`)
- Word template uploads rejected if placeholders are malformed (none at all is fine — they're marked on the page). On-page edits (`templates/word-edit.ts`) locate the selection by paragraph text + occurrence + non-whitespace offsets, refuse stale selections (409) and anything that would leave broken/nested placeholders, and write the file via temp file + rename. The rendered document has links, iframes and non-blob images stripped
- **Client visibility** (non-admins): clients they created (`Client.createdByUserId`) or have a job with — one SQL rule, `clientVisibleSql()` (`clients/client-access.ts`), used by the client list/detail checks, search and job creation (a non-admin can't open a job on a client they can't see)
- Search access control: non-admins only see clients they created or have jobs with, only active templates; each result type is dropped unless the caller has that resource's `:read` permission (Translators get no invoices)
- Translate endpoint: language code validation, 5000 char limit, 10s timeout, 30/min rate limit
- **Global guard chain (registration order in `app.module.ts`)**: `HoneypotGuard` (rejects writes with a filled hidden `_hp` field — bot trap) → `AbuseDetectionGuard` (blocks SQL-injection / XSS payloads in JSON bodies — not query/params, and multipart fields are not parsed yet when global guards run) → `ThrottlerGuard` (global 300 req/min) → `WriteThrottleGuard` (120 write ops/min per user or IP). `AdminGuard` is applied per-controller (needs `req.user`).
- **`GlobalExceptionFilter`** (`main.ts`): logs full technical details server-side, returns only sanitized messages to clients (no stack traces, SQL, or file paths); maps TypeORM `QueryFailedError`/`EntityNotFoundError` to safe 409/404/400
- **Common-password blocklist**: registration/password-change reject the top ~550 breached passwords via `@IsNotCommonPassword` validator — also their stems with digits/symbols/leetspeak stripped (`Password1!`, `Welcome1!`, `P@ssw0rd2024`)
- Password reset and invite tokens are single-use, claimed with a conditional `UPDATE … WHERE used = false` (safe under concurrent requests); reset revokes all sessions
- Rate limiting: login (15/min), register (10/min), refresh (30/min **per user** — `RefreshThrottleGuard`, after the token is verified; 300/min per IP, and exempt from the per-IP write throttle, since offices share one IP), forgot-password (3/min), verify-reset (10/min), reset-password (5/min), change-password (5/min), invite (5/hr). Global fallback 300/min + 120 writes/min per identity.
- **Activity (audit) log** (`modules/audit/`): routes marked `@Audited('area.action', { target, body, bodyKeys, refs, responseId })` are recorded by the global `AuditInterceptor` **after they succeed** (failed/404 requests never). The target's label is read before the handler (deletes keep their name); `body` records listed values (never secrets), `bodyKeys` only the field names (settings). `AuditLog` has no FKs (actor name/target label are snapshots); `tenantId` NULL = platform-wide; platform actions on an organization carry its id + `byPlatform`. `GET /audit-log` (+ `/actors`) for the organization's Admin, `GET /platform/audit-log` for platform admins; kept 730 days (`AuditService.removeOld`, 04:15); purged with the tenant. Mark new sensitive routes with `@Audited`
- Centralized frontend logger (ready for Sentry/external service)
- Frontend: `ErrorBoundary` component wraps the app (`layout.tsx`) — graceful fallback UI on render errors
- Frontend: sidebar items hidden based on user permissions (no Invoices/Reports for Translator role); pages wrapped in `RequirePermission` (`components/RequirePermission.tsx`) show a no-access state instead of failing requests (invoices, reports)
- Frontend: dashboard gracefully handles 403 for non-admin users
- Frontend: unsaved changes warning on document fill page — `useUnsavedChangesGuard(dirty)` (`lib/unsaved-changes.ts`) covers browser close and in-app links; shell code that navigates with `router.push` (Topbar search/notifications) calls `confirmLeave()` first
- Frontend: status transitions enforced (only valid next states selectable)
- Frontend: fully responsive (mobile hamburger menu, table scroll, stacked forms)

## Database & Performance
- **Schema management**: dev uses TypeORM `synchronize` (auto-sync entities→schema); **production runs migrations** (`synchronize: false`, `migrationsRun: true` on boot). Gated by `NODE_ENV`, overridable via `DB_SYNCHRONIZE=true|false`. Config in `database.config.ts`; CLI DataSource in `config/data-source.ts`.
  - Migration scripts (in `backend/`): `npm run migration:generate -- src/migrations/Name`, `migration:run`, `migration:revert`, `migration:show`. All build first (CLI runs against compiled `dist/`).
  - `src/migrations/*-InitialBaseline.ts` is the baseline (full current schema, validated: generates zero diff against the live schema).
  - Migrations build the **complete** schema (checked 2026-11: fresh DB from migrations alone boots; `migration:generate` finds no drift). `*-GoLiveFixes` is idempotent (`ADD COLUMN/INDEX IF NOT EXISTS`) so it runs safely on prod's synchronize-built schema.
  - **Prod cutover runbook**: docs/OPS.md §0 + §5 (stamp the first five migrations, `DB_SYNCHRONIZE=false`, deploy — GoLiveFixes then runs). Every schema change after that is a new migration file.
  - Seed always creates the single `app_settings` (platform) row; every tenant gets its `tenant_settings` row when created (numbering locks it — `lockTenantSettings()` self-heals a missing one).
  - `*-MultiTenancy` moves any pre-existing data into one "Default organization" (old app settings become its settings); on an empty DB it creates no tenant.
- Connection pool: 20 max, 10s connect timeout, 30s idle timeout (configurable via env)
- Graceful shutdown: `app.enableShutdownHooks()` drains pool on SIGTERM/SIGINT
- Transactions: job creation, invoice creation/update and document save-values wrapped in a transaction. Invoice **and job** numbers: `MAX()+1` (invoices: for the current prefix), per tenant, generated inside the create transaction after locking the tenant's `tenant_settings` row (serializes concurrent creates in that tenant only). Prefix max 15 chars (invoiceNumber is varchar(20))
- Never `save()` an entity loaded with a `cascade: true` relation after replacing that relation's rows separately — TypeORM writes the stale loaded rows back. Use `update()` for the scalars (see `InvoicesService.update`)
- No eager loading on entities — all relations loaded explicitly per query
- List endpoints use `attachRelationCount()` for counts (not full relation joins)
- N+1 eliminated: batch `IN()` queries, `Promise.all` for parallel validation
- `recalculateTotal` uses DB `SUM()` aggregation (not in-memory)
- Cron job overlap prevention: in-memory lock + error handling + logging
- `job_users` has a unique `(job_id, user_id)` index; `assignUser` turns a lost race (ER_DUP_ENTRY) into a permission update
- Indexes on filter columns: `jobs.status`, `jobs.deadline`, `invoices.status`, `invoices.dueDate`, `notifications(user_id, isRead)`, `invoice_payments.paidAt` (declared with `@Index` on the entities so synchronize and migrations agree)
- Overdue invoice check: single batch `UPDATE` (not N individual saves)

## File Management
- **Data folder**: `DATA_DIR` (`common/utils/data-dir.ts`; server `C:\inetpub\www\translate\data`, dev: the working folder) — uploads in `uploads/<tenantId>/<jobs|passports|templates>/` (`tenantDiskStorage()`), exports in `tmp/` (deleted after streaming). Never write elsewhere: the server gives the API's app pool change rights on those folders only
- Physical files deleted on entity removal (job files, passport copies, templates) — always **after** the DB delete succeeds, never before
- Linked job files share the original's `filePath`; `unlinkUnreferencedFiles()` (jobs.service) deletes a file only when no `JobFile` row references it any more
- Export files (PDF/DOCX) deleted from disk after streaming to client
- Old word template files deleted when replaced with new upload (after the new path is saved)
- Document save-values only accepts field ids from the document's own template

## Deployment
- Server **SRV25** (Windows Server 2025, rebuilt Dec 2026), `translate.fancyshark.com` behind the **Cloudflare proxy** (Full (strict), `*.fancyshark.com` Origin Certificate). The server rules in `C:\Users\Samer\Documents\coding\vps-admin\DEPLOYING.md` apply; the site's notes: `vps-admin\handoffs\handoff-translation.md`. **docs/OPS.md** has the go-live, update, rollback and IP-test steps
- **Deploys from GitHub**: you push to `main`; Samer runs `deploy\server-update.ps1` on the server as Administrator (database dump first, pull, build in `repo\`, new `releases\<date>-<commit>\`, switch the `current` link, health check; `-Rollback`). No deploy key, no SSH, no PM2. `deploy\server-setup.ps1` is the one-time setup (folders + rights, app pools, site, `config\backend.env`)
- **IIS + HttpPlatformHandler** runs both parts (`deploy/iis/web.frontend.config` → site root, Next standalone `server.js`, pool `TranslationAssistant`; `web.api.config` → application `/api`, `dist/src/main.js`, pool `TranslationAssistantApi`); always running + preloaded (Sunday 04:00 restarts). Ports come from `HTTP_PLATFORM_PORT`; the backend listens on `HOST=127.0.0.1`
- Backend settings in `C:\inetpub\www\translate\config\backend.env`, read through **`ENV_FILE`** (outside the web folders; secrets never in web.config, git or a command line — command lines are logged on the server). Frontend build settings (`NEXT_PUBLIC_*`) in `config\frontend-build.env`
- **Visitor IP**: the web.config rule **replaces** `X-Forwarded-For` with `REMOTE_ADDR`; `TRUST_CLOUDFLARE=true` then trusts `CF-Connecting-IP` only from Cloudflare's ranges (`common/utils/client-ip.ts`), else the connection address — the origin also answers directly, so never trust a client-sent header otherwise
- Backups: the update script dumps the database to `backups\db` before each update (MariaDB login from `C:\ProgramData\vps-backup\mariadb.cnf`); the weekly server backup (restic) takes `C:\inetpub\www` + every database

## Conventions
- **Lint is clean** (backend 0/0, frontend 0 errors) — keep it that way: `npm run lint` in each app. Backend tests relax `no-unsafe-*` (supertest bodies are `any`).
- Config factories (`config/app.config.ts`, `config/database.config.ts`) read `process.env` inside the function, never at module load — `.env` is loaded by `ConfigModule.forRoot` after these files are imported.
- `GlobalExceptionFilter` logs every database error server-side (error level) even when it is mapped to a 400 for the client.
- Admins cannot change their own role or active status (`PATCH /users/:id`, `/deactivate`); deactivating by any route revokes the user's sessions.
- Backend request typing: `getRequest<AuthenticatedRequest>()` behind the `jwt` guard, `MaybeAuthenticatedRequest` in global guards (they run before auth, so `req.user` is absent there), `RefreshRequest` on `/auth/refresh` — all in `common/types/authenticated-request.ts`. Raw queries: always `getRawOne<{...}>()` + `Number()`.
- Temp export downloads: `streamThenDelete(filePath, res)` (deletes on success, error and client abort).
- Frontend: no setState directly in effects or `Date.now()` in render (React Compiler lint) — derive state, use `useNow()` + `formatTimeAgo()`, `uid()` for client ids, `useSyncExternalStore` for module stores (see `lib/toast.tsx`, `lib/confirm.tsx`). `api.*` resolves empty response bodies as `undefined`.
- Frontend API calls: always `api.*` — including uploads (`api.upload(path, formData, 'POST')`) and file exports (`api.download(path, fallbackName)`); never raw `fetch` with the token, which skips refresh. `authedFetch` refreshes at most once at a time (shared promise + `navigator.locks` across tabs, because refresh tokens are one-time use) and never refreshes on `/auth/login|register|…` (there a 401 means bad credentials). `ApiError.message` is always a string (validation arrays joined).
- Async click/submit handlers: `try/catch/finally` — busy flags reset in `finally`, errors shown (`toast.error` or the form's error area). Client fields use `<ClientPicker>` (`components/ui/ClientPicker.tsx`): a searchable combobox that queries `/clients?search=` as you type — never a `<select>` of a fetched list (the API caps pages at 100). `useClient(id)` (`lib/use-client.ts`) loads one client by id.
- Dates and money: frontend `formatDate()` / `formatDateTime()` / `formatCurrency()` (`lib/format.ts`) — dates follow the organization's `dateFormat` (carried on the profile as `tenant.dateFormat`, set by the auth context), amounts use the currency symbol where one exists. Backend documents use `formatDateOnly()` / `formatMoney()` (`common/utils/display-format.ts`). Never `toLocaleDateString()` or `` `${currency} ${n.toFixed(2)}` ``. Currency inputs are `<CurrencySelect>` (`components/ui/CurrencySelect.tsx`). Date inputs are `<DateInput>` (`components/ui/DateInput.tsx`: typed in the organization's format, calendar button, value stays `YYYY-MM-DD`) — never a native `type="date"` (it shows the browser's locale format)
- All API routes prefixed with `/api/`
- RBAC permissions follow `resource:action` format (e.g., `clients:create`)
- Database migrations managed via ORM (synchronize in dev, migrations in prod)
- All tables searchable and sortable
- File uploads validated against allowed types and max size (configurable in settings)
- Security-first: input validation, parameterized queries, rate limiting, CSRF protection
- Font: Plus Jakarta Sans (body), JetBrains Mono (code/monospace)

## Color Palettes
Eight palettes (user selects in Settings > Appearance; saved per user in `colorPalette`):
Indigo Minimal (default) `#4F46E5`, Ocean Blue `#1D4ED8`, Teal Focus `#0D9488`, Slate & Amber `#334155`, Violet `#7C3AED`, Orchid `#A21CAF`, Copper `#C2410C`, Forest `#15803D`.
- A palette only sets `--brand`, `--brand-hover`, `--brand-accent` (`globals.css` `[data-palette]`); all tints, dark-mode lifts and text-on-tint colours are derived. Adding one = a CSS line + `PALETTE_OPTIONS` (`lib/theme-context.tsx`) + the `@IsIn` list in `UpdateUserDto`.
- Light + dark mode supported (separate toggle from palette). Until a choice is saved on the browser (e.g. login/sign-up on a new device) the theme follows the system `prefers-color-scheme`. `--color-text-muted` meets 4.5:1 on cards and the page background in both modes — keep it that way. Text on a tinted background uses `text-primary-text` / tone classes, never `text-primary` (unreadable in dark mode).

## UI Kit (`frontend/src/components/ui/`)
- Use these instead of hand-written class strings: `Button`/`buttonClass()` (primary/secondary/ghost/danger; Cancel = secondary), `Input`/`Select`/`Textarea`/`SearchInput`/`Field`, `Badge`, `PageHeader`, `EmptyState`, `Alert`, `SegmentedControl` (≤4 options), `TableCard`/`SortableTh`/`RowChevron`/`Pagination` (`DataTable.tsx`), `ClientPicker`, outline icons in `icons.tsx`.
- CSS component classes behind them live in `globals.css` `@layer components` (`.btn*`, `.input`, `.card`, `.data-table`, `.badge`, `.tone-*`, `.segmented`). Status colours: `lib/status.ts` maps → tone classes.
- Clickable table rows: `<tr data-href onClick=…>` + `<RowChevron />` as the last cell.
- "← Back" on detail pages and forms: `<BackLink href=… label=… />` (`components/ui/BackLink.tsx`) / `useGoBack()` (`lib/go-back.ts`) — returns to the page the user came from via the Navigation API (same-page tab/filter entries and finished forms `/jobs/new`, `/invoices/new`, template setup skipped), else the fixed fallback. After creating something, `router.replace` to it so Back doesn't return to the form
- Overdue = open job (`OPEN_JOB_STATUSES`) past its deadline: `isJobOverdue(job, todayLocal(useNow()))` from `lib/status.ts`. Keys → labels: `humanize()` (`lib/format.ts`).
- Fully on React kit components: app shell (Sidebar/Topbar), dashboard, Clients/Jobs/Invoices/Templates lists, Settings > Appearance. Buttons (`<Button>`) and badges (`<Badge>`) are on the kit everywhere except the designer's toolbar chips. Other inputs use the kit's CSS classes directly (`className="btn btn-primary"`, `input`, `card`, `data-table`, `tone tone-*`) — swap to the React components when you touch them; never reintroduce hand-written button/input class strings.

## Database Entities

### Auth & Users
- **Tenant** — name, status (pending/active/suspended/closing), source (platform/signup), plan (reserved), approvedAt, deletionRequestedAt/ByUserId/Reason, deleteAfter
- **TenantSettings** — tenantId (1:1), companyName, companyAddress, companyLogo (inline PNG/JPEG data URL, ≤1 MB, `PATCH/DELETE /settings/logo`), companyTaxId, bankDetails (printed as "Payment details" on invoices), invoiceFooter (pre-fills new invoices' notes), dateFormat (`DD/MM/YYYY` default | `MM/DD/YYYY` | `YYYY-MM-DD`), baseCurrency, invoicePrefix, maxUploadSizeMb, allowedFileTypes (JSON), googleTranslateApiKey. The single business identity of the organization: invoice PDF/Word exports and invoice emails use these (there is no per-user "My Business" any more)
- **User** — email (unique platform-wide), password (bcrypt), firstName, lastName, avatar, isActive, emailVerified, colorPalette, darkMode, mustChangePassword, emailReminders (daily reminder email, default on), roleId, tenantId (NULL = platform admin), refreshToken
- **EmailVerificationToken** — token, userId, expiresAt, used (self sign-up, 24 h)
- **Role** — name, description, tenantId (NULL = platform), isBuiltIn, overridesRoleId (an organization's copy of a default), jobScope (`all`|`assigned`), seesPrices. M2M with Permission via `role_permissions`
- **Permission** — resource, action (e.g., `clients:create`)
- **InviteToken** — token, email, firstName, lastName (optional, pre-fill), roleId, tenantId, expiresAt, used, usedByUserId
- **Session** — userId, refreshTokenHash, ip, userAgent, lastUsedAt, revoked. One row per active login; powers session list/revoke and logout-everywhere.
- **PasswordResetToken** — token, userId, expiresAt, used. 32-byte single-use, 30-min expiry.

### Settings
- **AppSettings** (platform, one row) — smtpHost/Port/Secure/User/Pass/From, appBaseUrl, signupsEnabled, deletionGraceDays
- **Language** — code, name, direction (ltr/rtl), isActive, tenantId (NULL = global, managed by the platform admin; unique (tenant, code), global codes unique via the service)
- **LabelOption** — category (email/phone/address), value, sortOrder, tenantId (NULL = global). Configurable labels for client contact info.
- **FreeformJobType** — name, description, prices, isActive, tenantId (per organization)

### Clients
- **Client** — type (company/person), name, taxId, notes, createdByUserId
- **ClientEmail** — email, label, isPrimary. Multiple per client.
- **ClientPhone** — phone, label, isPrimary. Multiple per client.
- **ClientAddress** — address, label, isPrimary. Multiple per client.
- **Contact** — firstName, lastName, email, phone, role, notes. Only on company-type clients.
- **PassportCopy** — label, filePath, originalName, mimeType, fileSize. Reference images for name spellings.

### Templates
- **Template** — type (designer/word/simple), name, description, pricePerPage, discountedPricePerPage, layoutJson, wordFilePath, wordFileName, isActive (false = **draft**, hidden when creating jobs), languages (M2M `template_languages`: the document / **target** languages — "Translated into"), sourceLanguages (M2M `template_source_languages`: "Translated from")
  - **Setup wizard** (`/templates/new`, `/templates/:id/setup?step=`; `templates/setup-wizard.tsx`): ① name/price/source + target languages/type → ② Word file (upload the document as filled in by hand — no placeholders needed; it's shown on the page with `docx-preview` (`templates/word-editor.tsx`) and the user selects text → **Make a field** (`POST /:id/word/mark`, label in the first document language, existing field reused by name), clicks a field → remove it (`/word/unmark`, original words restored when known), clicks in a table row → **Repeat row** / Stop repeating (`/word/repeat`, `/word/unrepeat`; `removeBelow` deletes the filled-in example rows right below — same cells, no fields — counted on the page, offered as a checkbox); text selected in a repeating row → **Row number** (`{no}`). The `{#group}`/`{/group}` tags it writes are Word hidden text (`w:vanish`), so a narrow first column stays narrow — `{#group}` must open the row (the first cell), or Word doesn't repeat the row. Typed `{placeholders}` still work: they're picked up automatically (unlinked placeholders become fields, loop fields move into their group); typing instructions + example .docx from `GET /templates/example-docx` sit in a collapsed "Prefer to type the fields in Word?") → ③ fields (labels only in the document languages — the first is required, others fall back to it; type guessed from the name by `guessFieldType()`; fields missing from the file flagged via preview `orphans`) → ④ try it (`POST /templates/:id/test-export` renders sample values, nothing saved) → ⑤ activate or save as draft. Designer skips ②; pricing-only goes ① → ⑤. New templates are created as drafts
  - **Languages**: a template with source/target languages set is only offered (job form, add-document) and accepted (`POST /jobs`, add line item → 400) for those source/target languages; none set = any language. The wizard (①) and Settings tab require both for word/designer templates. **Job form**: the languages come from the chosen templates (the languages all of them share: one → set and locked, several → a choice among them, none → "different languages, use separate jobs"); template rows only offer templates sharing languages with the other rows; with no template (or templates without languages) the user picks
  - **Designer type**: layout built with block-based designer, stored in layoutJson
  - **Word type**: .docx file uploaded, placeholders like `{field_name}` replaced on export
    - Repeatable groups: `{#group_key}` … `{/group_key}` repeats the enclosed paragraphs/table row once per entry (no nesting). `{no}` inside a loop is built in (`ROW_NUMBER`, not a field): the entry's number 1, 2, 3…; outside a loop it's reported as malformed. **Pages**: a translation has one page per page of the original, so a Word template describes ONE page and every value carries `pageNumber` (document form: Page 1 / Page 2 / + Add page; lists per page, entries numbered on from earlier pages, empty fixed fields shown with page 1's value as a hint). At export (`pageNumbers()` > 1) `wrapInPages()` (`templates/word-pages.ts`) wraps the body in `{#__pages}` with a page break before every page but the first; each page gets its own values, missing fixed values fall back to page 1 (docxtemplater outer scope), `{no}` continues across pages. `{#last}…{/last}` / `{#first}…{/first}` (`PAGE_SECTIONS`) show only on the last / first page — built in, not lists; list names `first`/`last`/`__pages` are refused. Designer documents use page 1. Placeholders are scanned in the body **and** headers/footers (`wordTemplateText()`, `templates/word-text.ts`). The document form labels entries by the list name ("Member 3", "+ Add member") One scanner (`templates/word-placeholders.ts`) validates upload + preview; "Create Fields for All" puts fields found inside a loop into that group; preview warns when a loop field has a different `groupKey`. A group field used outside any loop exports its first entry
  - **Designer type** export: `field`/`field-row` blocks showing group fields repeat once per entry (`collectFieldValues()` in export.service); labels come from the target language (`fieldLabelResolver()`). An empty layout exports a default document: title, fixed fields in sortOrder, one table per group
  - **Simple type**: pricing only, no fields or layout (used for freeform jobs). The wizard no longer creates them — priced services without a document are Freeform Types (Settings); existing simple templates keep working
- **TemplateField** — fieldKey, fieldType (text/textarea/number/date/image), sortOrder, required, groupKey. Keys (and group keys) must match the Word placeholder rule `/^[a-zA-Z_][a-zA-Z0-9_]*$/` (`FIELD_KEY_PATTERN`)
  - Fields with same `groupKey` form a repeatable set (e.g., family extract rows)
  - Fields with no `groupKey` are fixed (appear once)
- **TemplateFieldLabel** — label text per language per field (M2O to Language)

### Jobs
- **Job** — jobNumber (auto: JOB-0001), type (template/freeform), title, description, clientId, contactId, sourceLanguageId, targetLanguageId (nullable for non-translation), status (the **stage**), customStatusId (a status within the stage, null = the stage itself), deadline, calculatedTotal, finalPrice, isFreeOfCharge, freeOfChargeReason, paymentCurrency, paymentAmount, notes
  - Status flow: quote → accepted → in_progress → delivered → invoiced → paid (+ lost, cancelled). These are **stages** (`common/tenancy/job-stages.ts`: `STAGE_TRANSITIONS`, `LOCKED_STAGES`, `OPEN_STAGES`) — every behaviour (locking, open/overdue, invoicing, allowed moves) follows the stage
  - **Job statuses** (`modules/job-statuses/`, `JobStatus`): named statuses inside a stage — platform defaults (`tenantId` NULL, `/platform/job-statuses`; seeded: Proofreading in In progress) + each organization's own (`/job-statuses`, Settings › Job Statuses, Admin). Each has a tone (the app's tone names), sort order and `notify` (`none`/`assignees`/`admins`/`both`: in-app + email to those with `emailReminders` on; core stages keep notifying the job's people in-app). An organization hides defaults and recolours stages in `TenantSettings.jobStatusPrefs`. `PATCH /jobs/:id/status` takes `status` (a stage) or `statusId` (`JobStatusesService.assertUsable`: own or a non-hidden default, active); moves inside a stage are free, between stages follow `STAGE_TRANSITIONS`. Any stage change by the system (invoice sent/paid/cancelled, reopen) clears `customStatusId`. A status jobs still have can't be deleted (hide it). Frontend: `useJobStatuses()` / `statusOptions()` (`lib/job-statuses.ts`), `<JobStatusBadge>`, `<JobStatusesEditor>`
  - Locked when delivered/invoiced/paid — reopen to edit. The lock covers the job's files and documents too (reads/exports still allowed; invoicing is unaffected)
  - Documents auto-created for non-simple template line items
- **JobLineItem** — jobId, templateId, description, pageCount, pricePerPage, discountedPricePerPage, useDiscountedPrice, lineTotal
- **JobUser** — jobId, userId, permissionLevel (view/edit). Controls job access.
- **JobFile** — jobId, category (source/translated), fileName, filePath, fileSize, mimeType, linkedFromJobId

### Documents
- **Document** — jobId, templateId, status (draft/completed), clonedFromId
- **DocumentFieldValue** — documentId, templateFieldId, pageNumber, entryIndex, value

### Invoices
- **Invoice** — invoiceNumber (auto: INV-0001), clientId, status (draft/sent/paid/overdue/cancelled), issueDate, dueDate, subtotal, taxRate, taxAmount, total, notes, currency, paidAt, paidAmount, createdByUserId
  - Status flow: draft → sent → paid (or overdue → paid). Any → cancelled. Cancelled → draft.
  - **'paid' is never set by hand** — only by recording payments. Partial payments keep the invoice sent/overdue (UI: "partially paid") until the balance is 0; then paid, paidAt = last payment date. Deleting a payment reopens a paid invoice (sent, or overdue past due date). Can't cancel an invoice with payments.
  - Sending invoice transitions linked jobs to 'invoiced'. Paid in full → jobs 'paid'; reopened → back to 'invoiced'.
  - paidAmount = sum of payments (null when none); paidAt = date fully paid (null otherwise)
- **InvoiceItem** — invoiceId, jobId (optional link), description, quantity, unitPrice, lineTotal, sortOrder
- **InvoicePayment** — invoiceId (cascade), amount, paidAt (date), method, note, createdByUserId. Recorded in a transaction with a row lock on the invoice (no overpayment races); amounts above the balance are refused

### Notifications
- **Notification** — userId, type (job_status_change/deadline_approaching/invoice_overdue/job_assigned), title, message, link, isRead
  - Auto-created on: job status changes, user assignment, deadline within 3 days, invoice overdue
  - Daily cron at 8 AM checks deadlines and overdue invoices (@nestjs/schedule), then emails each person their new reminders in one message (`emailReminders()` → `MailService.sendReminders`) — active users of active organizations with `User.emailReminders` on (default; switch on the Notifications page)

## API Endpoints

### Auth (`/api/auth`)
- `POST /login` — Login; returns `{ user, accessToken }`, sets `refresh_token` httpOnly cookie
- `POST /register` — Register with invite token (same response/cookie as login)
- `POST /refresh` — Rotate tokens (reads `refresh_token` cookie via `jwt-refresh` strategy)
- `POST /logout` — Invalidate refresh token + clear cookie
- `POST /logout-everywhere` — Revoke all sessions + clear cookie
- `GET /sessions` — List active sessions
- `DELETE /sessions/:sessionId` — Revoke a specific session
- `GET /profile` — Get current user
- `POST /invite` — Generate invite token (admin only, `@AdminOnly()`; optional firstName/lastName)
- `POST /invite-details` — Public: email/names/organization/role of a usable invite (pre-fills `/register`)
- `GET /invites`, `POST /invites/:id/resend` (new link, +7 days, re-emailed; 10/hr), `DELETE /invites/:id` — the organization's unused invites (Admin; another organization's id → 404)
- `POST /file-token` — Short-lived token for file viewing
- `POST /forgot-password` — Request a password reset token
- `POST /verify-reset-token` — Check a reset token is valid (returns masked email)
- `POST /reset-password` — Set a new password with a valid token

### Organization (`/api/organization`) — the caller's own (Admin)
- `GET/POST/DELETE /deletion-request` — status / request (confirmName, password, reason?) / withdraw

### Users (`/api/users`)
- Full CRUD + `PATCH /:id/activate`, `PATCH /:id/deactivate`, `POST /:id/reset-password` (admin: one-time temporary password). `GET /` (admin) includes each user's `openJobCount` (quote/accepted/in progress jobs they're assigned to)
- `GET /profile/me` + `PATCH /profile/me` — Read / self-update own profile, no `users:*` permission needed (no role/active change)
- `POST /change-password`

### Roles (`/api/roles`) — the organization's (Admin)
- `GET /` (with `source` default|customized|own, `locked`, `userCount`), `GET /permissions` (areas × actions), `POST /`, `PATCH /:id` (a default → the organization's copy), `POST /:id/reset`, `DELETE /:id` (own roles nobody has)
- Platform: `GET/POST /api/platform/roles`, `PATCH/DELETE /api/platform/roles/:id` (defaults; list has `customizedBy`)

### Settings (`/api/settings`) — the caller's organization
- `GET /` + `PATCH /` — organization settings (PATCH: Admin)
- `GET /languages`, `GET /labels`, `GET /labels/:category` — global + the organization's own (read)
- `PATCH /logo` (multipart `logo`, magic-byte checked) / `DELETE /logo` — organization logo (Admin)
- `GET /getting-started` — the dashboard checklist in one request (Admin)
- CRUD `/freeform-job-types` (writes: Admin)

### Platform (`/api/platform`) — platform admin only
- `GET /tenants?status=&search=` (with user counts, admins, status counts), `GET /tenants/:id` (+ accounts), `POST /tenants` (name, adminEmail → invite), `PATCH /tenants/:id`
- `POST /tenants/:id/approve|suspend|reactivate|reject` (reject = delete a pending sign-up), `POST /tenants/:id/invite` (optional firstName/lastName)
- `POST /tenants/:id/delete` (empty → purge now, else closing), `/decline-deletion`, `/restore`, `/purge`; `GET /tenants/:id` adds `dataCounts` + `deletionGraceDays`
- `POST /users/:id/reset-password`, `PATCH /users/:id/activate|deactivate` (tenant users only)
- `GET/PATCH /settings` (SMTP, app URL, signupsEnabled), CRUD `/languages`, CRUD `/labels` (global lists)
- `POST /api/mail/test` — SMTP test (platform admin)

### Clients (`/api/clients`)
- Full CRUD with search, type filter, sort, pagination
- `POST/PATCH/DELETE /:id/emails/:emailId` — Client emails
- `POST/PATCH/DELETE /:id/phones/:phoneId` — Client phones
- `POST/PATCH/DELETE /:id/addresses/:addressId` — Client addresses
- CRUD `/:id/contacts` — Contacts (company clients only)
- `POST/GET/DELETE /:id/passports` — Passport copy uploads
- `GET /:id/passports/:copyId/file` — Serve passport file (token via query param)

### Templates (`/api/templates`)
- Full CRUD with search, isActive filter, sort. The list returns summaries (languages + `fieldCount`, no fields/labels/layout) — `GET /:id` has everything
- `POST/PATCH/DELETE /:id/fields/:fieldId` — Template fields
- `PATCH /:id/fields/reorder` — Reorder fields
- `POST /:id/upload-word` — Upload Word template file
- `GET /:id/word-preview` — Get HTML preview + placeholder validation
- `POST /:id/word-placeholders` — Auto-create fields from placeholders (and move loop fields into their group)
- `GET /example-docx` — Example Word template; `POST /:id/test-export` — render with sample values (`templates:update`)
- `GET /:id/word-file` — the Word file (to render on the page); `POST /:id/word/mark|unmark|repeat|unrepeat` — edit it from the page (`templates:update`; body: `spot` {paragraphText, occurrence, start, end, text} + fieldKey/label/languageId | restore | groupKey). `GET /:id/word-preview` adds `hint` when there are no placeholders
- Create/update take `languageIds` (target/document languages) and `sourceLanguageIds`; create takes `isActive` (wizard: false = draft)

### Jobs (`/api/jobs`)
- Full CRUD with search, status filter (one status or comma-separated), `hasDeadline=true`, client filter, `assignee=<userId>|me|none` (admins), sort, pagination; list rows carry `assignees` (names). `POST /` takes `assignToUserId` (admins; an active user of the organization — default: the creator, so an admin can be the translator); assigning refuses deactivated users
- `PATCH /:id/status` — Update job status
- `POST /:id/reopen` — Reopen a locked job
- `POST/DELETE /:id/users/:userId` — Assign/remove users
- `POST/PATCH/DELETE /:id/line-items/:itemId` — Job line items
- `POST /:id/files` — Upload source/translated files (with FileValidationPipe)
- `GET /:id/files/:fileId/download` — Download a job file (attachment, `application/octet-stream`; view-only assignees allowed)
- `POST /:id/files/link` — Link file from another job
- `DELETE /:id/files/:fileId` — Remove file

### Documents (`/api/documents`)
- `GET /by-job/:jobId` — List documents for a job
- `GET /search-clone` — Search completed documents for cloning
- `GET /:id` — Get document with template fields and values
- `POST /` — Create document (with optional cloneFromId)
- `POST /:id/save-values` — Save all field values (replace)
- `PATCH /:id/status` — Mark draft/completed
- `POST /:id/clone` — Clone document to another job
- `POST /:id/export` — Export to .docx (designer: generate, word: replace placeholders)
- `DELETE /:id` — Remove document

### Translate (`/api/translate`)
- `GET /status` — `{ configured }` (is a key set)
- `POST /` — Google Translate proxy (text, from, to). Validated: language codes (ISO 639-1), max 5000 chars, 10s timeout, 30 req/min. 503 when no key

### Invoices (`/api/invoices`)
- Full CRUD with search, status/client/date filters, sort, pagination
- `GET /by-job/:jobId` — List invoices linked to a job
- `PATCH /:id/status` — Update invoice status (validated transitions)
- `POST /:id/record-payment` — Record a (partial) payment: `paidAmount`, optional `paidAt`, `method`, `note`; ≤ balance due
- `DELETE /:id/payments/:paymentId` — Delete a payment (recomputes paidAmount/status)
- `POST /:id/export-pdf` — Export invoice as PDF
- `POST /:id/export-word` — Export invoice as Word (.docx)

### Job statuses (`/api/job-statuses`)
- `GET /` (jobs:read) — the 8 stages with their tone and statuses (`source` default|own, `hidden`, `jobCount`)
- `POST /`, `PATCH /:id` (own: name/tone/notify/sortOrder/hidden; a default: `hidden` only), `DELETE /:id` (unused own), `PATCH /stages/:stage` {tone} — Admin
- Platform: `GET/POST /api/platform/job-statuses`, `PATCH/DELETE /api/platform/job-statuses/:id`
- Jobs: `GET /jobs?statusId=` (comma-separated), `POST /jobs` takes `statusId` (an open stage)

### Notifications (`/api/notifications`)
- `GET /` — List notifications (filterable by isRead, paginated)
- `GET /unread-count` — Get unread count
- `PATCH /:id/read` — Mark as read
- `POST /mark-all-read` — Mark all read

### Calendar (`/api/calendar`)
- `GET /events?month=5&year=2026` — Get events (job deadlines + invoice due dates)

### Reports (`/api/reports`)
- `GET /dashboard-stats` — Active jobs, monthly revenue, pending invoices, due this week (open jobs only — quote/accepted/in progress, same as the dashboard's Upcoming deadlines)
- `GET /revenue?period=monthly&from=2026-01&to=2026-05` — Revenue over time (sum of payments by payment date — partial payments count when received). `from`/`to`: `YYYY-MM` (whole month) or `YYYY-MM-DD`, inclusive, else 400. Monthly results include every month in range (0 when no payments)
- `GET /by-client` — Revenue per client
- `GET /job-status` — Jobs by status breakdown

### Search (`/api/search`)
- `GET /?q=term` — Global search across clients, jobs, templates, invoices (min 2 chars)

## Frontend Pages
- `/login` — Login page (public, links to Forgot Password and — when sign-ups are open — Create an account; offers to resend the confirmation email)
- `/signup` — Public sign-up (organization + first admin, terms/privacy consent, Turnstile when configured)
- `/verify-email?token=` — Confirms a sign-up's email
- `/terms`, `/privacy` — Draft legal pages (`NEXT_PUBLIC_LEGAL_OPERATOR` / `NEXT_PUBLIC_LEGAL_CONTACT`) — **review before opening sign-ups**
- `/platform/job-statuses` — default job statuses (platform admin)
- `/platform` — Organizations (platform admin): status filter, pending approvals, approve/reject, create + invite
- `/platform/tenants/:id` — Organization detail: rename, approve/reject/suspend/reactivate, accounts (reset password, (de)activate), invite another admin
- `/forgot-password` — Request a reset link (public). In dev shows the generated reset link directly (no email service).
- `/reset-password?token=` — Verify token and set a new password (public)
- `/` — Dashboard: summary cards (reports:read), Upcoming deadlines (open jobs, overdue in red; admins toggle Everyone / Mine), admin Getting started checklist. The platform admin is redirected to `/platform`
- `/clients` — Client list with search, type filter, sort, pagination
- `/clients/:id` — Client detail (Overview with info/emails/phones/addresses cards, Contacts tab, Passport Copies tab, Jobs tab)
- `/templates` — Template list (table + card view toggle, search, status filter, sort; banner listing word/designer templates without source/target languages, linking to `/templates/:id?tab=settings`)
- `/templates/new`, `/templates/:id/setup` — Setup wizard (see Templates entity)
- `/templates/:id` — Template detail (status line + Setup wizard button, Fields tab with inline table editor limited to the document languages, Layout Designer tab, Word Template tab, Settings tab with document languages)
- `/jobs` — Jobs list with search, status filter, Assigned column, admin "Assigned to" filter (`?assignee=`: everyone / mine / unassigned / a colleague), sort, pagination
- `/jobs/new` — Create job form (starts with one template row; title optional — left empty it becomes "<documents> — <client>"; description behind "+ Add a description"; `?clientId=` pre-selects the client; type, client, deadline, line items with template selection — options show the template's language pair — pricing, then Languages, set by the templates when they define them)
- `/jobs/:id` — Job detail (Details tab, Documents tab, Source Files, Translated Files, linked invoice display, "Create Invoice" button on delivered jobs)
- `/documents/:id` — Document fill page (template fields, GT popup, save/complete/export; **autosaves** 2.5 s after the last change — saves are serialized, and a save that finished while typing continued doesn't clear the unsaved flag)
- `/invoices` — Invoice list with search, status/client filters, sort, pagination
- `/invoices/new` — Create invoice form (client, dates, tax rate, line items with job linking). Supports `?jobId=` query param for pre-fill from job detail page
- `/invoices/:id` — Invoice detail (status workflow, edit mode for drafts, Record Payment modal for partial/full payments, payments list with delete, balance due, line items with job links, PDF/Word export buttons)
- `/calendar` — Month grid calendar (job deadlines + invoice due dates, day detail panel)
- `/team` — Team (organization Admin only; sidebar group "Organization", `adminOnly` nav item): invite (optional names, role), pending invites (copy link / resend / cancel), members (role, open jobs → `/jobs?assignee=…&from=team` with "← Back to Team" restoring the scroll position, (de)activate, reset password, delete), and **Roles** (`#roles`, `components/RolesEditor.tsx`): each role as an areas × View/Create/Edit/Delete table, job scope and prices; New role, Edit (in place), Reset to default, Delete. `/platform/roles` — the same editor for the platform defaults
- `/notifications` — Full notifications list with read/unread filter + "Email me reminders" switch
- `/activity` — the organization's activity log (Admin; sidebar "Organization"): who did what, filter by area/person/search. `/platform/activity` — what platform admins did
- `/reports` — Reports page (Revenue: range presets — last 6/12 months, this/last year — with total + best month, monthly/weekly; Revenue line chart, By Client bar chart, Job Status donut chart via recharts — charts live in `reports/charts.tsx`, loaded with `next/dynamic` so recharts stays off other pages)
- `/settings` — Settings (`?tab=general|uploads|…` opens a tab). Organization admin: General (identity + logo, currency, invoice prefix, date format, Google Translate, delete organization), File Uploads, Appearance, Security, Job Statuses, Freeform Types (`?tab=users|roles` → redirects to `/team`). Platform admin: Email & Sign-ups, Languages, Labels (global), Appearance, Security

## File Upload Validation
- `FileValidationPipe` checks every upload against:
  - `maxUploadSizeMb` from the uploader's organization settings
  - `allowedFileTypes` from the organization settings (if list is non-empty, only those extensions accepted)
- Applied to passport copy uploads and job file uploads
- Word template uploads additionally validated for placeholders (reject if malformed)

## Build Phases
- [x] Phase 1: Project setup
- [x] Phase 2: Auth & Users (JWT, RBAC, login, user/role management, seeder)
- [x] Phase 3: Settings (app config, languages, file upload limits)
- [x] Phase 4: Clients (companies/persons, contacts, passport uploads, search/sort/paginate)
- [x] Phase 5: Templates (CRUD, field definitions, labels per language)
- [x] Phase 6: Document Designer (block-based + Word template with placeholders)
- [x] Phase 7: Jobs (CRUD, status workflow, pricing, files, user assignment)
- [x] Phase 8: Documents (fill templates, GT popup, clone, repeatable groups)
- [x] Phase 9: Word Export (designer layout + Word placeholder replacement)
- [x] Phase 10: Invoicing (multi-job invoices, payment recording, status workflow)
- [x] Phase 11: Calendar (month grid, job deadlines + invoice due dates)
- [x] Phase 12: Notifications (in-app, bell badge, deadline/overdue cron)
- [x] Phase 13: Reporting (revenue charts, client breakdown, job status, dashboard stats)
- [x] Phase 14: Search (global search across clients, jobs, templates, invoices)
- [x] Phase 15: Multi-tenancy (organizations, platform admin, sign-up + approval) — plans/pricing later
