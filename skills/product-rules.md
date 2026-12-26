# Earned It Product Rules

- The authoritative domain, history, sharing, and credit rules are in `docs/shared-household-architecture.md`.
- A household has seven canonical shared weekday lists. Calendar-date completions never recur with a weekday list.
- Members have explicit parent/child roles. Device installations and CloudKit participants are separate identities.
- See [parent dashboard and History guidance](../README.md#how-families-use-it). Children see their own work and relevant household contributions.
- Keep authorization and mutation logic in `HouseholdStore` and `PermissionService`; never mutate domain facts from views.
- Retain streaks, excused-day neutrality, Monday to Sunday weeks, and the all-required-items allowance rule. See `AllowanceService.swift` for amount revisions, the bounded weekly history, and earned outcomes. Never add payments or transfers.
