# TestHub — الدليل الهندسي والتشغيلي (المراجعة الشاملة)

## البنية المعمارية الموحدة

- **المصادقة فقط عبر Firebase Authentication (`firebase/auth`)**: تسجيل البريد الإلكتروني وكلمة المرور مع إلزام التحقق من البريد، تسجيل الدخول عبر Google، واستعادة كلمة المرور. لا يُستخدم Firestore في أي جزء من التطبيق.
- **قاعدة البيانات والتخزين واللحظي عبر Supabase**:
  - جميع البيانات والجداول في PostgreSQL (`public.users`, `public.cards`, `public.test_groups`, `public.group_members`, `public.group_apps`, `public.group_app_tasks`, `public.group_daily_proofs`, `public.group_daily_proof_attempts`, `public.group_private_messages`, `public.reviews`, `public.notifications`, `public.app_ui_settings`).
  - التخزين عبر حاويات Supabase Storage (`public-assets`, `proofs`, `chat-uploads`, `group-proofs`) مع منع حفظ أي روابط `data:` أو `blob:` نهائياً.
  - المزامنة اللحظية عبر Supabase Realtime مع توثيق رمز Firebase ID Token (`syncSupabaseRealtimeAuth`) والرجوع التلقائي إلى REST polling عند انقطاع WebSocket، وتصفية الذاكرة والاشتراكات فوراً عند تسجيل الخروج أو حظر الحساب.
- **تجربة المجموعات (15 مطوراً × 14 يوماً)**:
  - شاشة البداية تعرض بطاقات مجموعات الاختبار مع البرواز الخارجي المزدوج وشارة الاسم المعدنية `GroupNameBadge` القابلتين للتخصيص من لوحة تحكم الأدمن.
  - بقي إنشاء بطاقة الاختبار ورفع الأيقونة إلى `public-assets` وحفظ الروابط الثلاثة عبر `CreateTestModal`.

## إعداد البيئة

انسخ `.env.example` إلى `.env.local` وأدخل القيم الجديدة:

- `VITE_FIREBASE_API_KEY`
- `VITE_FIREBASE_AUTH_DOMAIN`
- `VITE_FIREBASE_PROJECT_ID`
- `VITE_FIREBASE_APP_ID`
- `VITE_FIREBASE_MESSAGING_SENDER_ID`
- `VITE_FIREBASE_STORAGE_BUCKET`
- `VITE_SUPABASE_URL`
- `VITE_SUPABASE_ANON_KEY`

لا تضع `service_role` أو أي مفتاح سري في متغير يبدأ بـ `VITE_`.

## إعداد Firebase Authentication

1. أنشئ تطبيق Web في مشروع Firebase.
2. فعّل **Email/Password** و**Google** من Authentication → Sign-in method.
3. اضبط قالب رسالة التحقق من البريد، وأضف نطاق التطبيق إلى **Authorized domains**.
4. أدخل قيم إعدادات Web في `.env.local`.

## إعداد Supabase Third-Party Auth

في مشروع Supabase، فعّل **Firebase** ضمن **Authentication → Third-Party Auth**، وأدخل Project ID الخاص بمشروع Firebase. يجب أن يكون Firebase ID Token مقبولاً من Supabase قبل اختبار سياسات RLS أو دوال RPC.

## ترتيب تنفيذ SQL — مهم جداً

نفّذ الملفات التالية بالترتيب في SQL Editor بمشروع Supabase، ملفاً واحداً في كل مرة:

1. `001_testhub_core_schema_and_auth.sql`
2. `002_testhub_group_system.sql`
3. `003_testhub_auto_groups_capacity_15.sql`
4. `004_testhub_group_proofs_chat.sql`
5. `005_testhub_group_icons_edit_delete.sql`
6. `006_testhub_realtime_publication_fix.sql`
7. `007_testhub_delete_card_cascade_atomic.sql`
8. `008_testhub_realtime_and_icons_hardening.sql`
9. `009_testhub_group_frame_settings.sql`
10. `010_testhub_group_name_badge_settings.sql`
11. `011_testhub_audit_hardening.sql`
12. `012_testhub_account_and_proof_guards_fix.sql`
13. `013_testhub_proof_security_and_fail_closed_fix.sql`
14. `014_testhub_announcement_marquee_settings.sql`
15. `015_testhub_admin_multi_app_in_group.sql`

انتظر ظهور **Success** لكل ملف قبل تشغيل التالي. لا تنفذ ملفين بالتوازي.

**ممنوع تشغيل** `supabase/manual_maintenance/DO_NOT_AUTO_RUN_purge_all_cards_and_dependents.sql` أثناء التأسيس؛ هذا سكربت صيانة هدّام يحذف جميع بطاقات التطبيقات والبيانات المرتبطة بها ولا يدخل ضمن التأسيس التلقائي.

## إنشاء أول مدير

بعد تسجيل الحساب الجديد وتأكد ظهوره في `public.users`، عيّن حساب الإدارة يدوياً باستخدام UID الصحيح من Firebase:

```sql
UPDATE public.users
SET is_admin = true
WHERE id = 'FIREBASE_UID_OF_YOUR_ADMIN_ACCOUNT';
```

## حدود ما تم التحقق منه محلياً

تم التحقق محلياً من فحص TypeScript (`npx tsc --noEmit`)، والبناء (`npm run build`)، والتدقيق (`npm run lint` / `eslint`)، والاختبارات الوحدوية لمنطق دمج الأيقونات وصحة المزامنة وروابط التخزين وإعدادات الواجهة وشريط الإعلانات ودورة Hooks في نافذة التذكير. لم يتصل هذا المستودع بمشروع Firebase أو Supabase حي داخل بيئة التطوير (لعدم وجود `.env.local` هنا)؛ لذا يجب تنفيذ قائمة الاختبار الحية في `TESTHUB_ACCEPTANCE_TESTS_AR.md` بعد تطبيق ملفات SQL `001`–`015` وضبط مفاتيح البيئة.

## تشغيل محلي

```bash
npm install
npm run lint
npm run build
npm run dev
```