export const REQUIRED_SUPABASE_ROLE = 'authenticated' as const;

export interface MergedClaimsResult {
  claims: Record<string, unknown>;
  changed: boolean;
}

/**
 * Safely merges `{ role: 'authenticated' }` into a Firebase user's custom claims
 * while preserving any existing custom claims and never injecting admin flags.
 */
export function buildMergedAuthenticatedClaims(
  existingClaims?: Record<string, unknown> | null
): MergedClaimsResult {
  const source =
    existingClaims && typeof existingClaims === 'object' && !Array.isArray(existingClaims)
      ? existingClaims
      : {};

  const alreadyValid = source.role === REQUIRED_SUPABASE_ROLE;
  const merged: Record<string, unknown> = {
    ...source,
    role: REQUIRED_SUPABASE_ROLE,
  };

  return {
    claims: merged,
    changed: !alreadyValid,
  };
}
