import { describe, expect, it } from 'vitest';
import {
  validateAllAppTestingUrls,
  validateGoogleGroupUrl,
} from '../appUrlValidator';

describe('Google Groups URL normalization', () => {
  it('converts account-scoped group URLs to public group URLs', () => {
    expect(validateGoogleGroupUrl('https://groups.google.com/u/1/g/tag-tog')).toMatchObject({
      valid: true,
      normalizedUrl: 'https://groups.google.com/g/tag-tog',
    });
  });

  it('preserves supported group sub-pages while removing the account selector', () => {
    expect(validateGoogleGroupUrl('https://groups.google.com/u/0/g/tag-tog/members')).toMatchObject({
      valid: true,
      normalizedUrl: 'https://groups.google.com/g/tag-tog/members',
    });
  });

  it('keeps the three official testing links valid when their package names match', () => {
    const result = validateAllAppTestingUrls({
      groupUrl: 'https://groups.google.com/u/1/g/tag-tog',
      webOptInUrl: 'https://play.google.com/apps/testing/com.hbrah.app',
      downloadUrl: 'https://play.google.com/store/apps/details?id=com.hbrah.app',
    });

    expect(result.valid).toBe(true);
    expect(result.normalizedGroupUrl).toBe('https://groups.google.com/g/tag-tog');
    expect(result.normalizedWebOptInUrl).toBe(
      'https://play.google.com/apps/testing/com.hbrah.app'
    );
    expect(result.normalizedDownloadUrl).toBe(
      'https://play.google.com/store/apps/details?id=com.hbrah.app'
    );
  });
});
