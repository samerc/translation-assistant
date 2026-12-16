import { MiddlewareConsumer, Module, NestModule } from '@nestjs/common';
import { ConfigModule } from '@nestjs/config';
import { TypeOrmModule } from '@nestjs/typeorm';
import { ThrottlerModule, ThrottlerGuard } from '@nestjs/throttler';
import { ScheduleModule } from '@nestjs/schedule';
import { APP_GUARD, APP_INTERCEPTOR } from '@nestjs/core';
import { appConfig } from './config/app.config.js';
import { databaseConfig } from './config/database.config.js';
import { HoneypotGuard } from './common/guards/honeypot.guard.js';
import { AbuseDetectionGuard } from './common/guards/abuse-detection.guard.js';
import { WriteThrottleGuard } from './common/guards/write-throttle.guard.js';
import { UploadCleanupInterceptor } from './common/interceptors/upload-cleanup.interceptor.js';
import { TenantContextMiddleware } from './common/tenancy/tenant-context.js';
// AdminGuard is imported per-controller, not globally
import { HealthModule } from './modules/health/health.module.js';
import { MailModule } from './modules/mail/mail.module.js';
import { AuthModule } from './modules/auth/auth.module.js';
import { UsersModule } from './modules/users/users.module.js';
import { RolesModule } from './modules/roles/roles.module.js';
import { JobStatusesModule } from './modules/job-statuses/job-statuses.module.js';
import { SettingsModule } from './modules/settings/settings.module.js';
import { ClientsModule } from './modules/clients/clients.module.js';
import { TemplatesModule } from './modules/templates/templates.module.js';
import { JobsModule } from './modules/jobs/jobs.module.js';
import { DocumentsModule } from './modules/documents/documents.module.js';
import { TranslateModule } from './modules/translate/translate.module.js';
import { InvoicesModule } from './modules/invoices/invoices.module.js';
import { NotificationsModule } from './modules/notifications/notifications.module.js';
import { CalendarModule } from './modules/calendar/calendar.module.js';
import { ReportsModule } from './modules/reports/reports.module.js';
import { SearchModule } from './modules/search/search.module.js';
import { TenantsModule } from './modules/tenants/tenants.module.js';
import { PlatformModule } from './modules/platform/platform.module.js';
import { AuditModule } from './modules/audit/audit.module.js';

@Module({
  imports: [
    ConfigModule.forRoot({
      isGlobal: true,
      // On the server the settings file sits outside the web folders (ENV_FILE,
      // set in the API's web.config); in development, backend/.env.
      envFilePath: process.env.ENV_FILE || '.env',
      load: [appConfig],
    }),
    TypeOrmModule.forRoot(databaseConfig()),
    ThrottlerModule.forRoot({
      throttlers: [
        {
          ttl: 60000,
          limit: 300,
        },
      ],
    }),
    ScheduleModule.forRoot(),
    HealthModule,
    MailModule,
    AuthModule,
    UsersModule,
    RolesModule,
    JobStatusesModule,
    SettingsModule,
    ClientsModule,
    TemplatesModule,
    JobsModule,
    DocumentsModule,
    TranslateModule,
    InvoicesModule,
    NotificationsModule,
    CalendarModule,
    ReportsModule,
    SearchModule,
    TenantsModule,
    PlatformModule,
    AuditModule,
  ],
  controllers: [],
  providers: [
    // Guards execute in registration order.
    // 1. Honeypot — reject bots before anything else
    { provide: APP_GUARD, useClass: HoneypotGuard },
    // 2. Abuse detection — block SQL/XSS payloads
    { provide: APP_GUARD, useClass: AbuseDetectionGuard },
    // 3. Global rate limit — 100 req/min total
    { provide: APP_GUARD, useClass: ThrottlerGuard },
    // 4. Write throttle — 120 writes/min per user/IP
    { provide: APP_GUARD, useClass: WriteThrottleGuard },
    // Deletes multer disk uploads when the request fails (validation, 403, 404…)
    { provide: APP_INTERCEPTOR, useClass: UploadCleanupInterceptor },
    // AdminGuard is NOT global — it's added per-controller via @UseGuards()
    // because it needs req.user which is set by AuthGuard('jwt') at controller level
  ],
})
export class AppModule implements NestModule {
  // Per-request tenant context (read by the tenant-isolation safety net).
  configure(consumer: MiddlewareConsumer): void {
    consumer.apply(TenantContextMiddleware).forRoutes('{*path}');
  }
}
