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
