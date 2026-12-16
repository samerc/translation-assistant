import { isAbsolute, join, resolve } from 'path';

/**
 * Where the app keeps files it writes: `DATA_DIR` (on the server
 * C:\apps\translation-assistant\data, outside the code, writable by the site's
 * app pool only), else the working folder (development).
 *   <data>/uploads/<tenantId>/<jobs|passports|templates>/  uploaded files
 *   <data>/tmp/                                           exports, deleted after streaming
 * Read when called (not at import), since .env is loaded after the modules.
 */
export function dataDir(): string {
  const dir = process.env.DATA_DIR?.trim();
  if (!dir) return process.cwd();
  return isAbsolute(dir) ? dir : resolve(process.cwd(), dir);
}

export const uploadsDir = (...parts: string[]) =>
  join(dataDir(), 'uploads', ...parts);

export const tmpDir = (...parts: string[]) => join(dataDir(), 'tmp', ...parts);
