import fs from 'node:fs';
import path from 'node:path';
import React from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import { describe, it, expect } from 'vitest';
import {
  assertSafePersistedImageUrl,
  classifyImagePathType,
  classifyStorageSignError,
  clearSignedUrlCache,
  invalidateSignedUrlCache,
  isUsableAppIconUrl,
  isValidPersistedImageUrl,
  normalizeAppIconStorageValue,
  redactUrlSecrets,
  resolveStorageImageUrlDetailed,
  safeDecodeUriComponent,
} from '../../services/imageService';
import { AppImage, clearAppImageCaches } from '../../components/common/AppImage';
import {
  ANNOUNCEMENT_MARQUEE_MAX_LENGTH,
  DEFAULT_ANNOUNCEMENT_MARQUEE_SETTINGS,
  DEFAULT_STAR_SYSTEM_SETTINGS,
  buildSafeSelfProfileUpdatePayload,
  mapCardRow,
  mapProofRow,
  mapStarSettingsRow,
  mapTaskRow,
  mapTransactionRow,
  mapTransferRow,
  mapUserRow,
  mapViolationRow,
  mapWalletRow,
  normalizeAnnouncementMarqueeSettings,
} from '../../services/supabaseDataService';
import { classifyCreateCardError, formatSupabaseError } from '../../services/supabase';
import { AnnouncementMarquee } from '../../components/layout/AnnouncementMarquee';
import {
  validateGoogleGroupUrl,
  validatePlayTestingOptInUrl,
  validatePlayStoreUrl,
  validateAllAppTestingUrls,
} from '../appUrlValidator';

describe('Individual Star System & Security Suite', () => {
  it('maps individual cards across all lifecycle statuses and reward snapshots', () => {
    const availableCard = mapCardRow({
      id: 'card_1',
      owner_id: 'dev_1',
      owner_name: 'أحمد المطور',
      app_name: 'تطبيق تجريبي',
      app_icon_url: 'https://xyz.supabase.co/storage/v1/object/public/public-assets/dev_1/icon.webp',
      opt_in_url: 'https://play.google.com/apps/testing/com.example.testhub',
      play_store_url: 'https://play.google.com/store/apps/details?id=com.example.testhub',
      group_url: 'https://groups.google.com/g/testhub-dev',
      status: 'available',
      download_reward_snapshot: 4,
      daily_reward_snapshot: 2,
      max_daily_days: 14,
      reward_stars_snapshot: 32,
      active_testers_count: 5,
      completed_testers_count: 2,
      joined_testers_count: 7,
    });
    expect(availableCard.status).toBe('available');
    expect(availableCard.webOptInUrl).toBe('https://play.google.com/apps/testing/com.example.testhub');
    expect(availableCard.downloadUrl).toBe('https://play.google.com/store/apps/details?id=com.example.testhub');
    expect(availableCard.packageName).toBe('com.example.testhub');
    expect(availableCard.rewardStarsSnapshot).toBe(32);
    expect(availableCard.downloadRewardSnapshot).toBe(4);
    expect(availableCard.dailyRewardSnapshot).toBe(2);
    expect(availableCard.activeTestersCount).toBe(5);
    expect(availableCard.completedTestersCount).toBe(2);

    expect(mapCardRow({ id: 'c2', status: 'testing' }).status).toBe('testing');
    expect(mapCardRow({ id: 'c3', status: 'completed' }).status).toBe('completed');
    expect(
      mapCardRow({
        id: 'c4',
        status: 'insufficient_balance',
        insufficient_balance_since: '2026-12-01T00:00:00Z',
      }).status
    ).toBe('insufficient_balance');
    expect(mapCardRow({ id: 'c5', status: 'available', is_suspended: true }).status).toBe('suspended');
    expect(mapCardRow({ id: 'c6', status: 'deleted_violations', is_suspended: true }).status).toBe(
      'deleted_violations'
    );
  });

  it('maps StarSystemSettings and UserWallet accurately with defaults and overrides', () => {
    const defaults = mapStarSettingsRow(null);
    expect(defaults).toEqual(DEFAULT_STAR_SYSTEM_SETTINGS);
    expect(defaults.downloadProofRewardStars).toBe(2);
    expect(mapStarSettingsRow({}).downloadProofRewardStars).toBe(2);
    expect(mapCardRow({ id: 'card_default_rewards' }).rewardStarsSnapshot).toBe(16);
    expect(mapCardRow({ id: 'card_default_rewards' }).downloadRewardSnapshot).toBe(2);
    expect(mapTaskRow({
      id: 'task_default_rewards',
      card_id: 'card_default_rewards',
      app_owner_id: 'owner_1',
      tester_id: 'tester_1',
    }).downloadRewardStars).toBe(2);
    expect(mapTaskRow({
      id: 'task_default_reserve',
      card_id: 'card_default_rewards',
      app_owner_id: 'owner_1',
      tester_id: 'tester_1',
    }).reservedStarsTotal).toBe(2);

    const custom = mapStarSettingsRow({
      publish_reward_stars: 8,
      download_proof_reward_stars: 5,
      daily_proof_reward_stars: 2,
      missed_day_penalty_stars: 3,
      commitment_bonus_stars: 10,
      commitment_points_per_clean_run: 15,
      grace_days_before_card_delete: 4,
      max_violations_before_freeze: 5,
      testing_duration_days: 14,
      badge_rules: {
        committed_tester_points: 15,
        trusted_tester_points: 40,
        testing_expert_points: 80,
        zero_violation_runs: 2,
      },
    });
    expect(custom.publishRewardStars).toBe(8);
    expect(custom.downloadProofRewardStars).toBe(5);
    expect(custom.dailyProofRewardStars).toBe(2);
    expect(custom.missedDayPenaltyStars).toBe(3);
    expect(custom.commitmentBonusStars).toBe(10);
    expect(custom.graceDaysBeforeCardDelete).toBe(4);
    expect(custom.maxViolationsBeforeFreeze).toBe(5);
    expect(custom.badgeRules.testingExpertPoints).toBe(80);
    expect(custom.badgeRules.zeroViolationRuns).toBe(2);

    const frozenWallet = mapWalletRow({
      user_id: 'u_frozen',
      available_stars: 3,
      reserved_stars: 17,
      total_earned_stars: 45,
      total_spent_stars: 25,
      total_penalties_paid: 4,
      total_penalties_received: 2,
      violations_count: 4,
      commitment_points: 20,
      is_frozen: true,
      freeze_reason: 'تجاوز الحد الأقصى للمخالفات (4/3)',
    });
    expect(frozenWallet.userId).toBe('u_frozen');
    expect(frozenWallet.availableStars).toBe(3);
    expect(frozenWallet.reservedStars).toBe(17);
    expect(frozenWallet.violationsCount).toBe(4);
    expect(frozenWallet.isFrozen).toBe(true);
    expect(frozenWallet.freezeReason).toContain('4/3');
  });

  it('enforces authoritative DB admin mapping and safe self-profile payloads', () => {
    const adminUser = mapUserRow({
      id: 'uid-admin-1',
      email: 'regular@example.com',
      name: 'Normal Name',
      avatar_url: 'https://example.com/a.webp',
      is_email_verified: true,
      is_admin: true,
      is_banned: false,
      is_restricted: false,
    });
    expect(adminUser.isAdmin).toBe(true);

    const nonAdminWithAdminEmail = mapUserRow({
      id: 'uid-user-2',
      email: 'admin@testhub.app',
      name: 'Super Admin',
      avatar_url: 'https://example.com/b.webp',
      is_email_verified: true,
      is_admin: false,
    });
    expect(nonAdminWithAdminEmail.isAdmin).toBe(false);

    const safePayload = buildSafeSelfProfileUpdatePayload({
      email: 'admin@example.com',
      name: 'Updated Name',
      avatarUrl: 'https://example.com/c.webp',
      isEmailVerified: true,
      nowIso: '2026-06-01T00:00:00.000Z',
    });
    expect('is_admin' in safePayload).toBe(false);
    expect('is_banned' in safePayload).toBe(false);
    expect('is_restricted' in safePayload).toBe(false);
  });

  it('validates image paths, secret redaction, and persisted URL checks', () => {
    expect(safeDecodeUriComponent('%E0%A4%A')).toBe('%E0%A4%A');

    const badStrings = [
      '',
      '   ',
      'null',
      'undefined',
      'NaN',
      'none',
      '[object Object]',
      'blob:https://site/123',
    ];
    for (const s of badStrings) {
      expect(isUsableAppIconUrl(s)).toBe(false);
      expect(normalizeAppIconStorageValue(s)).toBe('');
    }

    expect(
      classifyImagePathType('https://xyz.supabase.co/storage/v1/object/public/public-assets/u1/a.webp')
    ).toBe('storage_public_url');
    expect(
      classifyImagePathType('https://xyz.supabase.co/storage/v1/object/sign/proofs/u1/p.webp?token=SECRET_JWT')
    ).toBe('storage_signed_url');
    expect(classifyImagePathType('u1/app-icons/c1/icon.webp')).toBe('storage_relative_path');
    expect(classifyImagePathType('undefined')).toBe('malformed');
    expect(classifyImagePathType('blob:http://localhost:3000/abc')).toBe('blob_url');

    const redacted = redactUrlSecrets(
      'https://xyz.supabase.co/storage/v1/object/sign/proofs/u1/p.webp?token=eyJhbGciOiJTEST&apikey=supersecret'
    );
    expect(redacted).not.toContain('eyJhbGciOiJTEST');
    expect(redacted).not.toContain('supersecret');
    expect(redacted).toContain('[REDACTED]');

    expect(isValidPersistedImageUrl('data:image/png;base64,iVBORw0KGgo=')).toBe(false);
    expect(isValidPersistedImageUrl('blob:https://testhub.example/12345')).toBe(false);
    expect(
      isValidPersistedImageUrl('https://xyz.supabase.co/storage/v1/object/public/public-assets/u1/icon.webp')
    ).toBe(true);
    expect(isValidPersistedImageUrl('public-assets/u1/app-icons/c1/icon.webp')).toBe(true);

    expect(() => assertSafePersistedImageUrl('data:image/webp;base64,AAAA', 'أيقونة')).toThrow();
    expect(() => assertSafePersistedImageUrl('blob:http://localhost:3000/abc', 'أيقونة')).toThrow();
    expect(
      assertSafePersistedImageUrl(
        'https://xyz.supabase.co/storage/v1/object/public/public-assets/u1/icon.webp',
        'أيقونة'
      )
    ).toBe('https://xyz.supabase.co/storage/v1/object/public/public-assets/u1/icon.webp');
  });

  it('resolves private proofs signed URLs securely with token refresh and account isolation', async () => {
    clearSignedUrlCache();
    clearAppImageCaches();

    const samplePath = 'tester_uid_1/task_123/download/1735000000000_ab12cd.webp';

    let capturedBucket = '';
    let capturedPath = '';
    let signCalls = 0;
    let refreshCalls = 0;

    const okRes = await resolveStorageImageUrlDetailed(samplePath, 'proofs', undefined, {
      isConfigured: true,
      getCurrentUid: () => 'owner_uid_2',
      refreshToken: async () => {
        refreshCalls += 1;
        return 'fresh-token';
      },
      createSignedUrl: async (bucket, path) => {
        signCalls += 1;
        capturedBucket = bucket;
        capturedPath = path;
        return {
          data: {
            signedUrl: `https://xyz.supabase.co/storage/v1/object/sign/${bucket}/${path}?token=SIGNED_OK_1`,
          },
          error: null,
        };
      },
    });

    expect(capturedBucket).toBe('proofs');
    expect(capturedPath).toBe(samplePath);
    expect(okRes.signedSuccess).toBe(true);
    expect(okRes.requiresSigning).toBe(true);
    expect(okRes.retriedWithTokenRefresh).toBe(false);
    expect(signCalls).toBe(1);
    expect(refreshCalls).toBe(0);

    // Leading proofs/ prefix stripped cleanly without duplication
    let prefixedCapturedPath = '';
    await resolveStorageImageUrlDetailed(`proofs/${samplePath}`, 'public-assets', { forceSigned: true }, {
      isConfigured: true,
      getCurrentUid: () => 'owner_uid_2',
      createSignedUrl: async (bucket, path) => {
        prefixedCapturedPath = path;
        return {
          data: {
            signedUrl: `https://xyz.supabase.co/storage/v1/object/sign/${bucket}/${path}?token=SIGNED_STRIPPED`,
          },
          error: null,
        };
      },
    });
    expect(prefixedCapturedPath).toBe(samplePath);

    // 403 RLS error
    clearSignedUrlCache();
    const rlsDenied = await resolveStorageImageUrlDetailed(samplePath, 'proofs', undefined, {
      isConfigured: true,
      getCurrentUid: () => 'owner_uid_2',
      refreshToken: async () => {
        refreshCalls += 1;
        return 'should-not-run';
      },
      createSignedUrl: async () => ({
        data: null,
        error: { statusCode: 403, message: 'new row violates row-level security policy' },
      }),
    });
    expect(rlsDenied.signedSuccess).toBe(false);
    expect(rlsDenied.failureCategory).toBe('permission');
    expect(rlsDenied.url).toBe('');
    expect(refreshCalls).toBe(0);

    // 404 Not Found
    const notFoundRes = await resolveStorageImageUrlDetailed(
      'tester_uid_1/task_123/daily/missing.webp',
      'proofs',
      undefined,
      {
        isConfigured: true,
        getCurrentUid: () => 'owner_uid_2',
        createSignedUrl: async () => ({
          data: null,
          error: { statusCode: 404, message: 'Object not found' },
        }),
      }
    );
    expect(notFoundRes.failureCategory).toBe('not_found');
    expect(notFoundRes.signedSuccess).toBe(false);

    // Anon guard
    const anonSkipped = await resolveStorageImageUrlDetailed(samplePath, 'proofs', undefined, {
      isConfigured: true,
      getCurrentUid: () => null,
      createSignedUrl: async () => {
        throw new Error('Must not invoke createSignedUrl when Supabase Auth session is missing');
      },
    });
    expect(anonSkipped.errorCode).toBe('SUPABASE_AUTH_MISSING');
    expect(anonSkipped.failureCategory).toBe('token');

    expect(classifyStorageSignError({ message: 'JWT expired' }).category).toBe('token');
    expect(classifyStorageSignError({ message: 'Failed to fetch' }).category).toBe('network');

    // Single token refresh retry recovery
    clearSignedUrlCache();
    let tokenRetrySignCount = 0;
    let tokenRetryRefreshCount = 0;
    const recoveredAfterRefresh = await resolveStorageImageUrlDetailed(samplePath, 'proofs', undefined, {
      isConfigured: true,
      getCurrentUid: () => 'owner_uid_2',
      refreshToken: async () => {
        tokenRetryRefreshCount += 1;
        return 'new-supabase-jwt';
      },
      createSignedUrl: async (bucket, path) => {
        tokenRetrySignCount += 1;
        if (tokenRetrySignCount === 1) {
          return { data: null, error: { statusCode: 401, message: 'PGRST301: JWT expired' } };
        }
        return {
          data: {
            signedUrl: `https://xyz.supabase.co/storage/v1/object/sign/${bucket}/${path}?token=RECOVERED_2`,
          },
          error: null,
        };
      },
    });
    expect(recoveredAfterRefresh.signedSuccess).toBe(true);
    expect(recoveredAfterRefresh.retriedWithTokenRefresh).toBe(true);
    expect(tokenRetryRefreshCount).toBe(1);
    expect(tokenRetrySignCount).toBe(2);

    // Account switching cache isolation & invalidation
    clearSignedUrlCache();
    let currentSessionUid = 'tester_uid_1';
    let accountSwitchSignCalls = 0;
    const switchDeps = {
      isConfigured: true,
      getCurrentUid: () => currentSessionUid,
      createSignedUrl: async (
        bucket: 'public-assets' | 'proofs',
        path: string
      ) => {
        accountSwitchSignCalls += 1;
        return {
          data: {
            signedUrl: `https://xyz.supabase.co/storage/v1/object/sign/${bucket}/${path}?token=TOK_${currentSessionUid}`,
          },
          error: null,
        };
      },
    };
    const testerSigned = await resolveStorageImageUrlDetailed(samplePath, 'proofs', undefined, switchDeps);
    expect(testerSigned.url).toContain('TOK_tester_uid_1');
    currentSessionUid = 'owner_uid_2';
    const ownerSigned = await resolveStorageImageUrlDetailed(samplePath, 'proofs', undefined, switchDeps);
    expect(ownerSigned.url).toContain('TOK_owner_uid_2');
    expect(accountSwitchSignCalls).toBe(2);

    invalidateSignedUrlCache(samplePath, 'proofs', 'owner_uid_2');
    const afterEvict = await resolveStorageImageUrlDetailed(samplePath, 'proofs', undefined, switchDeps);
    expect(afterEvict.url).toContain('TOK_owner_uid_2');
    expect(accountSwitchSignCalls).toBe(3);

    // SSR render check for AppImage proof slot
    const proofMarkup = renderToStaticMarkup(
      React.createElement(AppImage, {
        src: samplePath,
        alt: 'Proof Thumbnail',
        fallbackType: 'proof',
        defaultBucket: 'proofs',
      })
    );
    expect(proofMarkup.length).toBeGreaterThan(0);
    clearAppImageCaches();
    clearSignedUrlCache();
  });

  it('normalizes and renders AnnouncementMarquee cleanly', () => {
    const defaults = normalizeAnnouncementMarqueeSettings(null);
    expect(defaults.isEnabled).toBe(false);
    expect(defaults.text).toBe('');

    const overLongText = 'أ'.repeat(ANNOUNCEMENT_MARQUEE_MAX_LENGTH + 40);
    const clamped = normalizeAnnouncementMarqueeSettings({
      is_enabled: true,
      marquee_text: overLongText,
      text_color: '#ABC123',
      background_color: 'invalid',
      border_color: '#00FF88',
      border_width: -2,
      duration_seconds: 120,
    });
    expect(clamped.isEnabled).toBe(true);
    expect(clamped.text.length).toBe(ANNOUNCEMENT_MARQUEE_MAX_LENGTH);
    expect(clamped.textColor).toBe('#abc123');
    expect(clamped.backgroundColor).toBe(DEFAULT_ANNOUNCEMENT_MARQUEE_SETTINGS.backgroundColor);
    expect(clamped.borderColor).toBe('#00ff88');
    expect(clamped.borderWidth).toBe(0);
    expect(clamped.durationSeconds).toBe(60);

    const hiddenHtml = renderToStaticMarkup(
      React.createElement(AnnouncementMarquee, {
        settings: { ...defaults, isEnabled: false, text: 'Hidden banner' },
      })
    );
    expect(hiddenHtml).toBe('');

    const activeHtml = renderToStaticMarkup(
      React.createElement(AnnouncementMarquee, {
        settings: {
          isEnabled: true,
          text: 'إعلان هام للمطورين — TestHub Stars',
          textColor: '#ffffff',
          backgroundColor: '#172033',
          borderColor: '#6366f1',
          borderWidth: 2,
          durationSeconds: 15,
        },
      })
    );
    expect(activeHtml).toContain('إعلان هام للمطورين — TestHub Stars');
    expect(activeHtml).toContain('testhub-marquee-viewport');
    expect(activeHtml).toContain('--marquee-duration:15s');
  });

  it('enforces strict 3-URL app testing validator and package match', () => {
    const g1 = validateGoogleGroupUrl('https://groups.google.com/g/testhub-testers?hl=ar#main');
    expect(g1.valid).toBe(true);
    expect(g1.normalizedUrl).toBe('https://groups.google.com/g/testhub-testers');

    const optValid = validatePlayTestingOptInUrl(
      'https://play.google.com/apps/testing/com.example.testhub_v2?hl=en#top'
    );
    expect(optValid.valid).toBe(true);
    expect(optValid.packageName).toBe('com.example.testhub_v2');

    const storeValid = validatePlayStoreUrl(
      'https://play.google.com/store/apps/details?id=com.example.testhub_v2&hl=ar&gl=EG'
    );
    expect(storeValid.valid).toBe(true);
    expect(storeValid.normalizedUrl).toBe('https://play.google.com/store/apps/details?id=com.example.testhub_v2');

    expect(validateGoogleGroupUrl('https://groups.google.com').valid).toBe(true);
    expect(validateGoogleGroupUrl('https://groups.google.com/').valid).toBe(true);
    expect(validateGoogleGroupUrl('https://groups.google.com/u/1/g/testhub-testers').valid).toBe(true);
    expect(validateGoogleGroupUrl('https://groups.google.com/forum/#!forum/testhub-testers').valid).toBe(true);
    expect(validateGoogleGroupUrl('https://groups.google.com/g/testhub-testers/join').valid).toBe(true);
    expect(validateGoogleGroupUrl('https://groups.google.com.evil.com/g/testers').valid).toBe(false);
    expect(validateGoogleGroupUrl('http://groups.google.com/g/testers').valid).toBe(false);
    expect(validatePlayTestingOptInUrl('https://tinyurl.com/optin').valid).toBe(false);
    expect(validatePlayStoreUrl('https://evil-play.google.com/store/apps/details?id=com.example.app').valid).toBe(
      false
    );
    expect(validatePlayStoreUrl('https://127.0.0.1/store/apps/details?id=com.example.app').valid).toBe(false);
    expect(validateGoogleGroupUrl('https://groups.google.com/g/team/../evil').valid).toBe(false);

    const mismatch = validateAllAppTestingUrls({
      groupUrl: 'https://groups.google.com/g/testhub-group',
      webOptInUrl: 'https://play.google.com/apps/testing/com.testhub.alpha',
      downloadUrl: 'https://play.google.com/store/apps/details?id=com.testhub.beta',
    });
    expect(mismatch.valid).toBe(false);
    expect(Boolean(mismatch.packageMismatchError)).toBe(true);

    const validBundle = validateAllAppTestingUrls({
      groupUrl: 'https://groups.google.com/g/testhub-group/about?hl=ar',
      webOptInUrl: 'https://play.google.com/apps/testing/com.testhub.alpha?hl=ar',
      downloadUrl: 'https://play.google.com/store/apps/details?id=com.testhub.alpha&gl=SA',
    });
    expect(validBundle.valid).toBe(true);
    expect(validBundle.packageName).toBe('com.testhub.alpha');
  });

  it('classifies Star-system RPC errors and frozen/duplicate errors cleanly', () => {
    const frozenDiag = classifyCreateCardError(
      { message: 'Account frozen: تجاوز الحد الأقصى للمخالفات' },
      { stage: 'card_publish' }
    );
    expect(frozenDiag.category).toBe('account_frozen');

    const missingRpcDiag = classifyCreateCardError(
      { code: 'PGRST202', message: 'Could not find the function publish_individual_card_atomic' },
      { stage: 'card_publish' }
    );
    expect(missingRpcDiag.category).toBe('missing_rpc');
    expect(missingRpcDiag.userMessage).toContain('publish_individual_card_atomic');

    expect(
      formatSupabaseError({ message: 'Duplicate screenshot rejected by hash' }, 'fallback')
    ).toContain('نفس صورة الإثبات');
    expect(
      formatSupabaseError({ message: 'Self-testing forbidden for own app' }, 'fallback')
    ).toContain('تطبيقك الشخصي');
    expect(
      formatSupabaseError({ message: 'Download proof required first' }, 'fallback')
    ).toContain('إثبات التحميل');
    expect(
      formatSupabaseError({ message: 'Daily proof already submitted for today' }, 'fallback')
    ).toContain('لا يمكن تكرار الإرسال');
    expect(
      formatSupabaseError({
        message: 'Daily proof can be submitted only once every 24 hours after the previous accepted proof',
      }, 'fallback')
    ).toContain('24 ساعة كاملة');
    expect(
      formatSupabaseError({ message: 'Daily proof already pending review' }, 'fallback')
    ).toContain('قيد المراجعة');
  });

  it('maps individual tasks, download/daily proofs, star ledger transactions, transfers, and violations accurately', () => {
    const task = mapTaskRow({
      id: 'task_100',
      card_id: 'card_1',
      app_owner_id: 'owner_uid',
      tester_id: 'tester_uid',
      status: 'active',
      google_group_joined: true,
      web_opt_in_completed: true,
      download_link_clicked: true,
      download_proof_status: 'approved',
      download_proof_rewarded: true,
      download_reward_stars: 3,
      daily_reward_stars: 1,
      reserved_stars_total: 17,
      reserved_stars_remaining: 14,
      total_reward_paid: 3,
      days_completed: 2,
      target_days: 14,
      violations_count: 0,
      group_url: 'https://groups.google.com/g/testhub-dev',
      web_opt_in_url: 'https://play.google.com/apps/testing/com.example.testhub',
      download_url: 'https://play.google.com/store/apps/details?id=com.example.testhub',
      package_name: 'com.example.testhub',
    });
    expect(task.googleGroupJoined).toBe(true);
    expect(task.webOptInCompleted).toBe(true);
    expect(task.downloadLinkClicked).toBe(true);
    expect(task.downloadProofRewarded).toBe(true);
    expect(task.reservedStarsRemaining).toBe(14);
    expect(task.totalRewardPaid).toBe(3);

    const proof = mapProofRow({
      id: 'proof_1',
      task_id: 'task_100',
      card_id: 'card_1',
      app_owner_id: 'owner_uid',
      tester_id: 'tester_uid',
      proof_kind: 'daily',
      proof_utc_date: '2026-12-06',
      day_number: 2,
      storage_path: 'tester_uid/task_100/daily_2.webp',
      file_hash: 'abc123sha256',
      status: 'approved',
      attempt_number: 1,
      reward_stars_paid: 1,
      attempts: [
        {
          id: 'att_1',
          proof_id: 'proof_1',
          task_id: 'task_100',
          attempt_number: 1,
          proof_kind: 'daily',
          storage_path: 'tester_uid/task_100/daily_2.webp',
          file_hash: 'abc123sha256',
          status: 'approved',
        },
      ],
    });
    expect(proof.proofKind).toBe('daily');
    expect(proof.rewardStarsPaid).toBe(1);
    expect(proof.attempts).toHaveLength(1);
    expect(proof.attempts[0].fileHash).toBe('abc123sha256');

    const tx = mapTransactionRow({
      id: 'tx_1',
      user_id: 'tester_uid',
      counterparty_user_id: 'owner_uid',
      card_id: 'card_1',
      task_id: 'task_100',
      proof_id: 'proof_1',
      tx_type: 'daily_reward',
      stars_delta: 1,
      reserved_delta: -1,
      balance_after: 9,
      reserved_after: 13,
      reason: 'مكافأة إثبات يومي',
    });
    expect(tx.starsDelta).toBe(1);
    expect(tx.balanceAfter).toBe(9);

    const transfer = mapTransferRow({
      id: 'tr_1',
      from_user_id: 'tester_uid',
      to_user_id: 'owner_uid',
      transfer_type: 'missed_day_penalty',
      stars_amount: 2,
      reason: 'تعويض يوم فائت',
    });
    expect(transfer.starsAmount).toBe(2);
    expect(transfer.transferType).toBe('missed_day_penalty');

    const violation = mapViolationRow({
      id: 'vio_1',
      user_id: 'tester_uid',
      beneficiary_owner_id: 'owner_uid',
      violation_date: '2026-12-06',
      violation_type: 'missed_day',
      penalty_stars_deducted: 2,
      penalty_stars_transferred: 2,
      reason: 'عدم رفع إثبات اليوم',
    });
    expect(violation.penaltyStarsDeducted).toBe(2);
    expect(violation.violationType).toBe('missed_day');
  });

  it('keeps the fixed 16-star card snapshot and protects the financial audit history on deletion', () => {
    const card = mapCardRow({
      id: 'card_snapshot_15',
      owner_id: 'owner_1',
      owner_name: 'Developer',
      app_name: 'Fixed reward card',
      app_icon_url: 'https://cdn.example.com/app.webp',
      group_url: 'https://groups.google.com/g/testers',
      opt_in_url: 'https://play.google.com/apps/testing/com.example.test',
      play_store_url: 'https://play.google.com/store/apps/details?id=com.example.test',
      reward_stars_snapshot: 16,
      download_reward_snapshot: 2,
      daily_reward_snapshot: 1,
      max_daily_days: 14,
    });

    expect(card.rewardStarsSnapshot).toBe(16);
    expect(card.downloadRewardSnapshot).toBe(2);
    expect(card.dailyRewardSnapshot).toBe(1);
    expect(card.maxDailyDays).toBe(14);

    const migration = fs.readFileSync(
      path.resolve(process.cwd(), 'supabase/migrations/20261210201500_preserve_star_audit_and_normalize_rewards.sql'),
      'utf8'
    );
    const rewardMigration = fs.readFileSync(
      path.resolve(process.cwd(), 'supabase/migrations/20261210210000_two_star_install_and_24h_daily_proof.sql'),
      'utf8'
    );
    expect(rewardMigration).toContain('ALTER COLUMN reward_stars_snapshot SET DEFAULT 16');
    expect(rewardMigration).toContain('ALTER COLUMN download_reward_snapshot SET DEFAULT 2');
    expect(migration).toContain('UPDATE public.cards');
    expect(migration).toContain('UPDATE public.user_violations SET card_id = NULL WHERE card_id = v_card.id');
    expect(migration).toContain('forfeited_stars=forfeited_stars+available_stars+reserved_stars');
    expect(migration).not.toContain('DELETE FROM public.star_transactions WHERE card_id = v_card.id');
    expect(migration).not.toContain('DELETE FROM public.star_transfers WHERE card_id = v_card.id');
  });
});
