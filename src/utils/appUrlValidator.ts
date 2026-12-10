export interface AppUrlValidationResult {
  valid: boolean;
  normalizedUrl?: string;
  packageName?: string;
  error?: string;
}

export interface AllAppUrlsValidationResult {
  valid: boolean;
  normalizedGroupUrl?: string;
  normalizedWebOptInUrl?: string;
  normalizedDownloadUrl?: string;
  packageName?: string;
  groupResult: AppUrlValidationResult;
  webOptInResult: AppUrlValidationResult;
  downloadResult: AppUrlValidationResult;
  packageMismatchError?: string;
  error?: string;
}

export const ANDROID_PACKAGE_REGEX = /^[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z0-9_]+)+$/;
const GOOGLE_GROUP_SLUG_REGEX = /^[a-zA-Z0-9._-]{2,100}$/;
const VALID_DOMAIN_REGEX =
  /^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(?:\.[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)+$/;

const CONTROL_OR_WHITESPACE_REGEX = /[\s\u0000-\u001f\u007f]/;
const UNSAFE_ASCII_REGEX = /[\\<>"{}|^`\u0080-\uffff]/;
const SUSPICIOUS_QUERY_OR_HASH_REGEX =
  /(?:javascript:|data:|vbscript:|file:|blob:|https?:\/\/|\/\/|\\\\|%3c|%3e|%2e%2e|<|>|["'`]|\.\.|(?:^|[?&#])(?:redirect|redirect_uri|return_to|next|url|target|continue)=)/i;
const IPV4_OR_NUMERIC_HOST_REGEX = /^(?:\d{1,3}(?:\.\d{1,3}){3}|0x[0-9a-f]+|\d+)$/i;

function parseStrictHttpsUrl(
  raw: string,
  expectedHost: string,
  fieldLabel: string
): { parsed?: URL; error?: string } {
  if (typeof raw !== 'string') {
    return { error: `رابط ${fieldLabel} غير صالح.` };
  }

  const trimmed = raw.trim();
  if (!trimmed) {
    return { error: `يرجى إدخال رابط ${fieldLabel}.` };
  }

  const lowerTrimmed = trimmed.toLowerCase();
  if (
    lowerTrimmed.startsWith('javascript:') ||
    lowerTrimmed.startsWith('data:') ||
    lowerTrimmed.startsWith('vbscript:') ||
    lowerTrimmed.startsWith('file:') ||
    lowerTrimmed.startsWith('blob:')
  ) {
    return { error: 'تم حظر الرابط: يُمنع استخدام روابط برمجية أو مخططات غير آمنة.' };
  }

  if (CONTROL_OR_WHITESPACE_REGEX.test(trimmed)) {
    return { error: 'تم رفض الرابط لاحتوائه على مسافات أو محارف تحكم غير صالحة.' };
  }

  if (UNSAFE_ASCII_REGEX.test(trimmed)) {
    return { error: 'تم رفض الرابط لاحتوائه على أحرف غير آمنة أو محارف غير مدعومة.' };
  }

  if (lowerTrimmed.startsWith('http://')) {
    return { error: 'يجب أن يبدأ الرابط ببروتوكول https:// الآمن فقط (تم رفض http://).' };
  }

  if (!lowerTrimmed.startsWith('https://')) {
    return { error: `يجب أن يبدأ رابط ${fieldLabel} بـ https:// بشكل صريح.` };
  }

  // Inspect raw authority & raw path before URL parser normalizes or resolves dot segments (..)
  const afterScheme = trimmed.slice('https://'.length);
  const authorityEndIdx = afterScheme.search(/[/?#]/);
  const rawAuthority = authorityEndIdx === -1 ? afterScheme : afterScheme.slice(0, authorityEndIdx);
  const rawRemainder = authorityEndIdx === -1 ? '' : afterScheme.slice(authorityEndIdx);
  const rawPathBeforeQuery = rawRemainder.split(/[?#]/)[0] ?? '';

  if (!rawAuthority) {
    return { error: 'صيغة الرابط غير مكتملة.' };
  }

  if (rawAuthority.includes('@')) {
    return { error: 'تم رفض الرابط: يُمنع تضمين بيانات دخول أو الرمز @ في النطاق.' };
  }

  if (rawAuthority.includes(':') || rawAuthority.includes('[') || rawAuthority.includes(']')) {
    return { error: 'تم رفض الرابط: يُمنع تحديد منفذ (Port) أو عنوان IP.' };
  }

  if (
    rawPathBeforeQuery.includes('..') ||
    /%2e/i.test(rawPathBeforeQuery) ||
    /%2f/i.test(rawPathBeforeQuery) ||
    /%5c/i.test(rawPathBeforeQuery) ||
    /(?:^|\/)\.(?:\/|$)/.test(rawPathBeforeQuery)
  ) {
    return { error: 'تم رفض الرابط: المسار يحتوي على مقاطع غير آمنة (..).' };
  }

  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    return { error: `صيغة رابط ${fieldLabel} غير صحيحة.` };
  }

  if (parsed.protocol !== 'https:') {
    return { error: 'يُسمح فقط ببروتوكول https:// الآمن.' };
  }

  if (parsed.username || parsed.password) {
    return { error: 'تم رفض الرابط: يُمنع تضمين اسم مستخدم أو كلمة مرور في الرابط.' };
  }

  if (parsed.port) {
    return { error: 'تم رفض الرابط: يُمنع استخدام منافذ مخصصة (Ports).' };
  }

  const host = parsed.hostname.toLowerCase();
  if (!host) {
    return { error: 'نطاق الرابط غير صالح.' };
  }

  if (host.includes('xn--') || lowerTrimmed.includes('xn--')) {
    return { error: 'تم رفض الرابط: يُمنع استخدام نطاقات Punycode (xn--).' };
  }

  if (IPV4_OR_NUMERIC_HOST_REGEX.test(host) || host.includes(':')) {
    return { error: 'تم رفض الرابط: يُمنع استخدام عناوين IP بدلاً من النطاق الرسمي.' };
  }

  if (host !== expectedHost) {
    return {
      error: `النطاق غير مسموح به (${host}). يجب أن يكون النطاق الرسمي حصراً: ${expectedHost}`,
    };
  }

  // Path traversal & encoded slash/dot checks on parsed/decoded path
  const rawPathSegment = parsed.pathname;
  let decodedPath = rawPathSegment;
  try {
    decodedPath = decodeURIComponent(rawPathSegment);
  } catch {
    return { error: 'تم رفض الرابط: ترميز المسار غير صالح.' };
  }

  if (
    rawPathSegment.includes('..') ||
    decodedPath.includes('..') ||
    /%2e/i.test(rawPathSegment) ||
    /%2f/i.test(rawPathSegment) ||
    /%5c/i.test(rawPathSegment)
  ) {
    return { error: 'تم رفض الرابط: المسار يحتوي على مقاطع غير آمنة (..).' };
  }

  if (parsed.search && SUSPICIOUS_QUERY_OR_HASH_REGEX.test(parsed.search)) {
    return { error: 'تم رفض الرابط: معاملات الاستعلام (Query) تحتوي على قيم مشبوهة.' };
  }

  if (parsed.hash && SUSPICIOUS_QUERY_OR_HASH_REGEX.test(parsed.hash)) {
    return { error: 'تم رفض الرابط: الجزء المرجعي (#) يحتوي على قيم غير آمنة.' };
  }

  return { parsed };
}

export function validateGoogleGroupUrl(raw: string): AppUrlValidationResult {
  const check = parseStrictHttpsUrl(raw, 'groups.google.com', 'Google Group');
  if (!check.parsed) {
    return { valid: false, error: check.error };
  }

  const pathname = check.parsed.pathname.replace(/\/+$/, '');

  // Pattern 1: canonical /g/<slug> or /g/<slug>/(about|members)
  const standardMatch = pathname.match(/^\/g\/([^/]+)(?:\/(about|members))?$/);
  if (standardMatch) {
    const slug = standardMatch[1];
    const suffix = standardMatch[2];
    if (
      GOOGLE_GROUP_SLUG_REGEX.test(slug) &&
      slug !== '.' &&
      slug !== '..' &&
      !slug.includes('..')
    ) {
      const normalizedUrl = `https://groups.google.com/g/${slug}${suffix ? `/${suffix}` : ''}`;
      return {
        valid: true,
        normalizedUrl,
      };
    }
  }

  // Pattern 2: canonical /a/<domain>/g/<slug> (with optional /about or /members)
  const workspaceMatch = pathname.match(/^\/a\/([^/]+)\/g\/([^/]+)(?:\/(about|members))?$/);
  if (workspaceMatch) {
    const domain = workspaceMatch[1].toLowerCase();
    const slug = workspaceMatch[2];
    const suffix = workspaceMatch[3];

    if (
      !domain.includes('xn--') &&
      !IPV4_OR_NUMERIC_HOST_REGEX.test(domain) &&
      VALID_DOMAIN_REGEX.test(domain) &&
      GOOGLE_GROUP_SLUG_REGEX.test(slug) &&
      slug !== '.' &&
      slug !== '..' &&
      !slug.includes('..')
    ) {
      const normalizedUrl = `https://groups.google.com/a/${domain}/g/${slug}${suffix ? `/${suffix}` : ''}`;
      return {
        valid: true,
        normalizedUrl,
      };
    }
  }

  // Google sometimes copies account-scoped links (/u/0/g or /u/1/g).
  // These can fail when opened by another tester/account, so canonicalize them
  // to the public group URL before saving or opening.
  const accountScopedMatch = pathname.match(/^\\/u\\/\\d+\\/g\\/([^/]+)(?:\\/(about|members))?$/);
  if (accountScopedMatch) {
    const slug = accountScopedMatch[1];
    const suffix = accountScopedMatch[2];
    if (
      GOOGLE_GROUP_SLUG_REGEX.test(slug) &&
      slug !== '.' &&
      slug !== '..' &&
      !slug.includes('..')
    ) {
      const normalizedUrl = `https://groups.google.com/g/${slug}${suffix ? `/${suffix}` : ''}`;
      return { valid: true, normalizedUrl };
    }
  }

  // Accept any other safe path/query/hash on https://groups.google.com
  const normalizedUrl =
    !pathname && !check.parsed.search && !check.parsed.hash
      ? 'https://groups.google.com'
      : `https://groups.google.com${
          check.parsed.hash.startsWith('#!') ? check.parsed.pathname : pathname || '/'
        }${check.parsed.search}${check.parsed.hash}`;

  return {
    valid: true,
    normalizedUrl,
  };
}

export function validatePlayTestingOptInUrl(raw: string): AppUrlValidationResult {
  const check = parseStrictHttpsUrl(raw, 'play.google.com', 'التسجيل كمختبر (Opt-in)');
  if (!check.parsed) {
    return { valid: false, error: check.error };
  }

  const pathname = check.parsed.pathname.replace(/\/+$/, '');
  const match = pathname.match(/^\/apps\/testing\/([^/]+)$/);
  if (!match) {
    return {
      valid: false,
      error:
        'مسار رابط Opt-in غير صالح. يجب أن يكون حصراً بصيغة: https://play.google.com/apps/testing/<packageName>',
    };
  }

  const packageName = match[1];
  if (packageName.length > 255 || !ANDROID_PACKAGE_REGEX.test(packageName)) {
    return {
      valid: false,
      error:
        'اسم الحزمة (Package Name) في رابط Opt-in لا يطابق صيغة حزمة أندرويد الرسمية (مثال: com.example.app).',
    };
  }

  return {
    valid: true,
    packageName,
    normalizedUrl: `https://play.google.com/apps/testing/${packageName}`,
  };
}

export function validatePlayStoreUrl(raw: string): AppUrlValidationResult {
  const check = parseStrictHttpsUrl(raw, 'play.google.com', 'متجر Google Play');
  if (!check.parsed) {
    return { valid: false, error: check.error };
  }

  const pathname = check.parsed.pathname.replace(/\/+$/, '');
  if (pathname !== '/store/apps/details') {
    return {
      valid: false,
      error:
        'مسار رابط متجر Google Play غير صالح. يجب أن يكون حصراً بصيغة: https://play.google.com/store/apps/details?id=<packageName>',
    };
  }

  const idValues = check.parsed.searchParams.getAll('id');
  if (idValues.length === 0) {
    return {
      valid: false,
      error: 'رابط متجر Google Play يفتقد معامل الحزمة الإلزامي (id=<packageName>).',
    };
  }

  if (idValues.length > 1) {
    return {
      valid: false,
      error: 'تم رفض الرابط لوجود أكثر من قيمة لمعامل الحزمة (id).',
    };
  }

  const packageName = idValues[0].trim();
  if (!packageName || packageName.length > 255 || !ANDROID_PACKAGE_REGEX.test(packageName)) {
    return {
      valid: false,
      error:
        'معامل الحزمة (id) في رابط Google Play لا يطابق صيغة حزمة أندرويد الرسمية (مثال: com.example.app).',
    };
  }

  return {
    valid: true,
    packageName,
    normalizedUrl: `https://play.google.com/store/apps/details?id=${packageName}`,
  };
}

export function validateAllAppTestingUrls(params: {
  groupUrl: string;
  webOptInUrl: string;
  downloadUrl: string;
}): AllAppUrlsValidationResult {
  const groupResult = validateGoogleGroupUrl(params.groupUrl);
  const webOptInResult = validatePlayTestingOptInUrl(params.webOptInUrl);
  const downloadResult = validatePlayStoreUrl(params.downloadUrl);

  let packageMismatchError: string | undefined;
  if (
    webOptInResult.valid &&
    downloadResult.valid &&
    webOptInResult.packageName &&
    downloadResult.packageName &&
    webOptInResult.packageName !== downloadResult.packageName
  ) {
    packageMismatchError = `عدم تطابق اسم الحزمة: رابط المختبرين يحمل (${webOptInResult.packageName}) بينما رابط المتجر يحمل (${downloadResult.packageName}). يجب أن يتطابقا لنفس التطبيق.`;
  }

  const valid = Boolean(
    groupResult.valid &&
      webOptInResult.valid &&
      downloadResult.valid &&
      !packageMismatchError
  );

  const firstError =
    groupResult.error ||
    webOptInResult.error ||
    downloadResult.error ||
    packageMismatchError;

  return {
    valid,
    normalizedGroupUrl: valid ? groupResult.normalizedUrl : undefined,
    normalizedWebOptInUrl: valid ? webOptInResult.normalizedUrl : undefined,
    normalizedDownloadUrl: valid ? downloadResult.normalizedUrl : undefined,
    packageName: valid ? downloadResult.packageName : undefined,
    groupResult,
    webOptInResult,
    downloadResult,
    packageMismatchError,
    error: valid ? undefined : firstError,
  };
}
