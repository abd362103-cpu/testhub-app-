# TestHub — الدليل الهندسي والتشغيلي (نظام النجوم الفردي)

## البنية المعمارية الموحدة

- **المصادقة فقط عبر Firebase Authentication (`firebase/auth`)**: تسجيل البريد الإلكتروني وكلمة المرور مع إلزام التحقق من البريد، تسجيل الدخول عبر Google، واستعادة كلمة المرور. لا يُستخدم Firestore في أي جزء من التطبيق.
- **قاعدة البيانات والتخزين واللحظي عبر Supabase**:
  - الجداول المعتمدة بعد الترحيل `025`:
    `users`, `user_identity_mappings`, `user_wallets`, `star_system_settings`, `star_transactions`, `star_transfers`, `cards`, `individual_test_tasks`, `individual_proofs`, `individual_proof_attempts`, `user_violations`, `admin_audit_logs`, `notifications`, `reviews`, `app_ui_settings`, `admin_recovery_keys`.
  - التخزين عبر حاويتي Supabase Storage فقط (`public-assets`, `proofs`) مع منع حفظ أي روابط `data:` أو `blob:` نهائياً.
  - المزامنة اللحظية عبر Supabase Realtime مع توثيق رمز Firebase ID Token (`syncSupabaseRealtimeAuth`) والرجوع التلقائي إلى REST polling عند انقطاع WebSocket.
- **نظام النجوم الفردي (`017` + `025`)**:
  - نشر التطبيق مجاناً مع مكافأة نشر تحددها الإدارة (`star_system_settings`).
  - اختبار فردي متدرج: الانضمام إلى Google Group (`groupUrl`)، ثم التفعيل عبر الويب، ثم التحميل وإثبات اليوم الأول، ثم الإثباتات اليومية ومراجعة المطور والاعتماد الذري للمكافآت والخصومات.

## إعداد البيئة

انسخ `.env.example` إلى `.env.local` وأدخل مفاتيح العميل:

- `VITE_FIREBASE_API_KEY`
- `VITE_FIREBASE_AUTH_DOMAIN`
- `VITE_FIREBASE_PROJECT_ID`
- `VITE_FIREBASE_APP_ID`
- `VITE_FIREBASE_MESSAGING_SENDER_ID`
- `VITE_FIREBASE_STORAGE_BUCKET`
- `VITE_SUPABASE_URL`
- `VITE_SUPABASE_ANON_KEY`

لا تضع `SUPABASE_SERVICE_ROLE_KEY` أو `FIREBASE_SERVICE_ACCOUNT` في أي متغير يبدأ بـ `VITE_`.

## ترحيلات قاعدة البيانات (`001`–`022` + `20261206000023`–`20261206000025`)

تستخدم الترحيلات الجديدة التسمية القياسية ذات 14 خانة (`YYYYMMDDHHmmss_name.sql`) لتوافق تكامل GitHub/Supabase (`Deploy to production`) وأمر `supabase db push`:

- `20261206000023_testhub_secure_atomic_recovery.sql`
- `20261206000024_testhub_identity_and_recovery_hardening.sql`
- `20261206000025_testhub_clean_individual_rebuild.sql`

## إجراء التنظيف الموحد والنسخ الاحتياطي عبر GitHub Actions أو Runner متصل

يوجد مسار العمل المؤتمت المحمي في:

- `.github/workflows/testhub-clean-rebuild.yml` (يعمل يدوياً عبر `workflow_dispatch` بوضع `audit_and_backup_only` ثم `execute_clean_rebuild`)
- `supabase/manual_maintenance/execute_clean_rebuild.ts`

يعمل السكربت افتراضياً بوضع المعاينة (`Dry-Run`)، ويدعم `--backup-only`، و`--firebase-and-storage-only`، و`--db-purge-only`، أو `--execute` بعد توافر المفاتيح السرية (`FIREBASE_SERVICE_ACCOUNT`, `SUPABASE_URL`, `SUPABASE_SERVICE_ROLE_KEY`, `SUPABASE_DB_URL`):

```bash
npx tsx supabase/manual_maintenance/execute_clean_rebuild.ts
npx tsx supabase/manual_maintenance/execute_clean_rebuild.ts --backup-only
npx tsx supabase/manual_maintenance/execute_clean_rebuild.ts --execute
```

ينفذ المسار المؤتمت بالترتيب الآمن:
1. فحص حالة الترحيلات الحية في Supabase (`schema_migrations` و`supabase migration list`) وأخذ نسخة احتياطية كاملة (`pg_dump` + JSON + Firebase Auth) والتحقق من قابليتها للاستعادة ورفعها كـ GitHub Artifact دائم قبل أي حذف.
2. التحقق من بقاء سجل المدير الوحيد `abd362103@gmail.com` في `public.users` وFirebase Auth دون تعارض هوية.
3. حذف حسابات Firebase Auth غير الإدارية وتنظيف Supabase Storage وحذف الحاويات القديمة (`chat-uploads`, `group-proofs`) قبل تطبيق الترحيل `20261206000025`.
4. تطبيق الترحيلات الجديدة (`20261206000023`–`20261206000025`) واستدعاء `admin_purge_legacy_trial_data_for_clean_rebuild('abd362103@gmail.com')` بصلاحية `service_role` مع التحقق النهائي.