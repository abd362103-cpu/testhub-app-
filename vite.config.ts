import tailwindcss from '@tailwindcss/vite';
import react from '@vitejs/plugin-react';
import fs from 'fs';
import path from 'path';
import zlib from 'zlib';
import { defineConfig, loadEnv, type Plugin } from 'vite';

const CRC32_TABLE = (() => {
  const table = new Uint32Array(256);
  for (let i = 0; i < 256; i++) {
    let c = i;
    for (let k = 0; k < 8; k++) {
      c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    }
    table[i] = c >>> 0;
  }
  return table;
})();

function crc32(buf: Buffer): number {
  let crc = 0xffffffff;
  for (let i = 0; i < buf.length; i++) {
    crc = CRC32_TABLE[(crc ^ buf[i]) & 0xff] ^ (crc >>> 8);
  }
  return (crc ^ 0xffffffff) >>> 0;
}

function toDosTimeDate(date: Date): { dosTime: number; dosDate: number } {
  const year = Math.max(1980, date.getFullYear());
  const dosTime =
    ((date.getHours() & 0x1f) << 11) |
    ((date.getMinutes() & 0x3f) << 5) |
    ((date.getSeconds() >> 1) & 0x1f);
  const dosDate =
    (((year - 1980) & 0x7f) << 9) |
    (((date.getMonth() + 1) & 0x0f) << 5) |
    (date.getDate() & 0x1f);
  return { dosTime, dosDate };
}

function collectProjectFiles(rootDir: string, currentDir = rootDir): string[] {
  const ignoredDirs = new Set([
    'node_modules',
    'dist',
    '.git',
    '.aistudio',
    '.vite',
    'coverage',
  ]);
  const results: string[] = [];
  const entries = fs.readdirSync(currentDir, { withFileTypes: true });
  entries.sort((a, b) => a.name.localeCompare(b.name));

  for (const entry of entries) {
    const absPath = path.join(currentDir, entry.name);
    const relPath = path.relative(rootDir, absPath).split(path.sep).join('/');

    if (entry.isDirectory()) {
      if (ignoredDirs.has(entry.name)) continue;
      if (relPath === 'public/assets/aistudio') continue;
      results.push(...collectProjectFiles(rootDir, absPath));
      continue;
    }

    if (!entry.isFile()) continue;
    if (relPath === 'public/testhub-project-archive.zip') continue;
    if (relPath === '.env' || /^\.env\..+\.local$/.test(entry.name) || entry.name === '.env.local') {
      continue;
    }
    if (entry.name.endsWith('.tmp') || entry.name === '.DS_Store') continue;
    results.push(absPath);
  }
  return results;
}

function buildProjectZipBuffer(rootDir: string): Buffer {
  const files = collectProjectFiles(rootDir);
  const localParts: Buffer[] = [];
  const centralParts: Buffer[] = [];
  let offset = 0;

  for (const absPath of files) {
    const relPath = path.relative(rootDir, absPath).split(path.sep).join('/');
    const archivePath = `testhub/${relPath}`;
    const nameBuf = Buffer.from(archivePath, 'utf8');
    const rawBuf = fs.readFileSync(absPath);
    const stat = fs.statSync(absPath);
    const { dosTime, dosDate } = toDosTimeDate(stat.mtime);
    const crc = crc32(rawBuf);

    let compBuf = rawBuf;
    let method = 0;
    if (rawBuf.length > 0) {
      const deflated = zlib.deflateRawSync(rawBuf, { level: 6 });
      if (deflated.length < rawBuf.length) {
        compBuf = deflated;
        method = 8;
      }
    }

    const localHeader = Buffer.alloc(30);
    localHeader.writeUInt32LE(0x04034b50, 0);
    localHeader.writeUInt16LE(20, 4);
    localHeader.writeUInt16LE(0x0800, 6);
    localHeader.writeUInt16LE(method, 8);
    localHeader.writeUInt16LE(dosTime, 10);
    localHeader.writeUInt16LE(dosDate, 12);
    localHeader.writeUInt32LE(crc, 14);
    localHeader.writeUInt32LE(compBuf.length, 18);
    localHeader.writeUInt32LE(rawBuf.length, 22);
    localHeader.writeUInt16LE(nameBuf.length, 26);
    localHeader.writeUInt16LE(0, 28);

    localParts.push(localHeader, nameBuf, compBuf);

    const centralHeader = Buffer.alloc(46);
    centralHeader.writeUInt32LE(0x02014b50, 0);
    centralHeader.writeUInt16LE(20, 4);
    centralHeader.writeUInt16LE(20, 6);
    centralHeader.writeUInt16LE(0x0800, 8);
    centralHeader.writeUInt16LE(method, 10);
    centralHeader.writeUInt16LE(dosTime, 12);
    centralHeader.writeUInt16LE(dosDate, 14);
    centralHeader.writeUInt32LE(crc, 16);
    centralHeader.writeUInt32LE(compBuf.length, 20);
    centralHeader.writeUInt32LE(rawBuf.length, 24);
    centralHeader.writeUInt16LE(nameBuf.length, 28);
    centralHeader.writeUInt16LE(0, 30);
    centralHeader.writeUInt16LE(0, 32);
    centralHeader.writeUInt16LE(0, 34);
    centralHeader.writeUInt16LE(0, 36);
    centralHeader.writeUInt32LE(0, 38);
    centralHeader.writeUInt32LE(offset, 42);

    centralParts.push(centralHeader, nameBuf);
    offset += localHeader.length + nameBuf.length + compBuf.length;
  }

  const centralDirBuf = Buffer.concat(centralParts);
  const eocd = Buffer.alloc(22);
  eocd.writeUInt32LE(0x06054b50, 0);
  eocd.writeUInt16LE(0, 4);
  eocd.writeUInt16LE(0, 6);
  eocd.writeUInt16LE(files.length, 8);
  eocd.writeUInt16LE(files.length, 10);
  eocd.writeUInt32LE(centralDirBuf.length, 12);
  eocd.writeUInt32LE(offset, 16);
  eocd.writeUInt16LE(0, 20);

  return Buffer.concat([...localParts, centralDirBuf, eocd]);
}

function projectArchivePlugin(): Plugin {
  const rootDir = import.meta.dirname;
  const archiveTarget = path.resolve(rootDir, 'public', 'testhub-project-archive.zip');

  return {
    name: 'testhub-project-archive',
    buildStart() {
      try {
        const zipBuffer = buildProjectZipBuffer(rootDir);
        fs.mkdirSync(path.dirname(archiveTarget), { recursive: true });
        fs.writeFileSync(archiveTarget, zipBuffer);
      } catch (err) {
        console.warn('[testhub-project-archive] Failed to refresh archive during build:', err);
      }
    },
    configureServer(server) {
      server.middlewares.use((req, res, next) => {
        const pathname = (req.url || '').split('?')[0];
        if (pathname === '/testhub-project-archive.zip' || pathname === '/api/project-archive.zip') {
          try {
            const zipBuffer = buildProjectZipBuffer(rootDir);
            res.setHeader('Content-Type', 'application/zip');
            res.setHeader(
              'Content-Disposition',
              'attachment; filename="testhub-project-archive.zip"'
            );
            res.setHeader('Content-Length', String(zipBuffer.length));
            res.setHeader('Cache-Control', 'no-store');
            res.end(zipBuffer);
            return;
          } catch (err) {
            console.warn('[testhub-project-archive] Failed to stream live archive:', err);
          }
        }
        next();
      });
    },
  };
}

function siteUrlReplacementPlugin(siteUrl: string): Plugin {
  const normalizedSiteUrl = siteUrl.replace(/\/+$/, '');
  const replaceSitePlaceholder = (content: string) =>
    content.replace(/%VITE_SITE_URL%|https:\/\/your-domain\.com/g, normalizedSiteUrl);

  return {
    name: 'testhub-site-url-replacement',
    transformIndexHtml: {
      order: 'pre',
      handler(html) {
        return replaceSitePlaceholder(html);
      },
    },
    configureServer(server) {
      server.middlewares.use((req, res, next) => {
        const pathname = (req.url || '').split('?')[0];
        if (pathname === '/robots.txt' || pathname === '/sitemap.xml') {
          const publicFile = path.resolve(import.meta.dirname, 'public', pathname.slice(1));
          if (fs.existsSync(publicFile)) {
            const raw = fs.readFileSync(publicFile, 'utf8');
            res.setHeader(
              'Content-Type',
              pathname === '/sitemap.xml' ? 'application/xml; charset=utf-8' : 'text/plain; charset=utf-8'
            );
            res.end(replaceSitePlaceholder(raw));
            return;
          }
        }
        next();
      });
    },
    closeBundle() {
      const distDir = path.resolve(import.meta.dirname, 'dist');
      for (const fileName of ['robots.txt', 'sitemap.xml']) {
        const target = path.join(distDir, fileName);
        if (fs.existsSync(target)) {
          const raw = fs.readFileSync(target, 'utf8');
          fs.writeFileSync(target, replaceSitePlaceholder(raw), 'utf8');
        }
      }
    },
  };
}

export default defineConfig(({ mode }) => {
  const fileEnv = loadEnv(mode, process.cwd(), '');
  const pickEnv = (...keys: string[]) => {
    for (const key of keys) {
      const val = (fileEnv[key] ?? process.env[key] ?? '').trim();
      if (val) return val;
    }
    return '';
  };

  const resolvedSupabaseUrl = pickEnv(
    'VITE_SUPABASE_URL',
    'SUPABASE_URL',
    'NEXT_PUBLIC_SUPABASE_URL'
  );
  const resolvedSupabaseAnonKey = pickEnv(
    'VITE_SUPABASE_ANON_KEY',
    'VITE_SUPABASE_PUBLISHABLE_KEY',
    'SUPABASE_ANON_KEY',
    'SUPABASE_PUBLISHABLE_KEY',
    'NEXT_PUBLIC_SUPABASE_ANON_KEY',
    'NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY'
  );
  const resolvedSiteUrl = pickEnv('VITE_SITE_URL', 'SITE_URL') || 'https://your-domain.com';

  const define: Record<string, string> = {};
  if (resolvedSupabaseUrl && !fileEnv.VITE_SUPABASE_URL && !process.env.VITE_SUPABASE_URL) {
    define['import.meta.env.VITE_SUPABASE_URL'] = JSON.stringify(resolvedSupabaseUrl);
  }
  if (resolvedSupabaseAnonKey && !fileEnv.VITE_SUPABASE_ANON_KEY && !process.env.VITE_SUPABASE_ANON_KEY) {
    define['import.meta.env.VITE_SUPABASE_ANON_KEY'] = JSON.stringify(resolvedSupabaseAnonKey);
  }

  return {
    plugins: [
      react(),
      tailwindcss(),
      projectArchivePlugin(),
      siteUrlReplacementPlugin(resolvedSiteUrl),
    ],
    define,
    resolve: {
      alias: {
        '@': path.resolve(import.meta.dirname, '.'),
      },
    },
    build: {
      rolldownOptions: {
        output: {
          codeSplitting: {
            groups: [
              {
                name: 'vendor-react',
                test: /node_modules[\\/](react|react-dom|scheduler)[\\/]/,
                priority: 30,
              },
              {
                name: 'vendor-firebase',
                test: /node_modules[\\/](firebase|@firebase)[\\/]/,
                priority: 25,
              },
              {
                name: 'vendor-supabase',
                test: /node_modules[\\/]@supabase[\\/]/,
                priority: 20,
              },
              {
                name: 'vendor-icons',
                test: /node_modules[\\/]lucide-react[\\/]/,
                priority: 15,
              },
            ],
          },
        },
      },
    },
    server: {
      // HMR is disabled in AI Studio via DISABLE_HMR env var.
      // Do not modify—file watching is disabled to prevent flickering during agent edits.
      hmr: process.env.DISABLE_HMR !== 'true',
      // Disable file watching when DISABLE_HMR is true to save CPU during agent edits.
      watch: process.env.DISABLE_HMR === 'true' ? null : {},
    },
  };
});