import tailwindcss from '@tailwindcss/vite';
import react from '@vitejs/plugin-react';
import fs from 'fs';
import path from 'path';
import { defineConfig, loadEnv, type Plugin } from 'vite';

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