# Supabase migration safety note

## Current production state

The connected Supabase project is using native Supabase Auth (`auth.uid()`) and its live schema contains the individual-star system, user profiles, wallets, tasks, proofs, transactions, and admin dashboard RPCs.

The production migration ledger returned by Supabase does **not** match the full historical migration file set in this repository. Some schema changes were applied outside the normal tracked migration sequence. This is migration-history drift, not proof that the corresponding SQL is safe to replay.

## Required safeguards

- Do **not** run `supabase db push`, `supabase migration up`, or replay SQL files with `psql -f` against production until the ledger has been reconciled.
- Do not mark historical migrations as applied merely because similarly named tables or functions exist. Compare every statement and data migration with the live schema first.
- Use the read-only audit and dry-run workflow for inspection only.
- Record each future database change as a new forward-only migration and apply it only after a reviewed diff and backup.
- Never reintroduce Firebase UID mapping tables or third-party Firebase JWT assumptions into the native Auth path.

The old bulk SQL deployment workflow was replaced with an Edge-Function-only workflow to prevent accidental production migration replay.

## Forward migration: 2026-12-10 star audit and reward snapshot correction

The forward-only migration `20261210201500_preserve_star_audit_and_normalize_rewards.sql` is applied to the connected production project.

- Card snapshot defaults are fixed at 15 total potential proof stars (1 installation proof + 14 daily proofs), with each proof snapshot set to 1.
- Existing card snapshot values are normalized; wallet balances and historical star totals are not rewritten.
- Deleting a card still closes and forfeits its card-scoped balance, but now preserves general-wallet `star_transactions` and `star_transfers` rows. Their card/task/proof references are set to NULL by the existing foreign keys.
- User violation history is retained with `card_id = NULL` when the card is deleted.
- The Bun lockfile was removed because it was stale (it still listed Firebase dependencies). `package-lock.json` is the canonical lockfile used by the repository's `npm ci` workflow.
