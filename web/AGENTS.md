<!-- BEGIN:nextjs-agent-rules -->
# This is NOT the Next.js you know

This version has breaking changes — APIs, conventions, and file structure may all differ from your training data. Read the relevant guide in `node_modules/next/dist/docs/` before writing any code. Heed deprecation notices.
<!-- END:nextjs-agent-rules -->

# Project Rules & Anti-Regression Guardrails

## Stack
- Next.js 16 (App Router), React 19, Tailwind CSS v4, next-intl v4, Supabase (@supabase/ssr), Vitest.

## Strict Modification Rules
1. *Surgical Edits Only:* Only modify lines directly required for the task. Never refactor, rename, or reorganize unrelated working code.
2. *Preserve Existing Props & Exports:* Do not change function signatures, component props, or API response shapes unless explicitly requested.
3. *File Size Limit:* Keep newly created components and utilities concise (ideally under ~250 lines). When modifying an existing file over 250 lines, make surgical edits in place first; only extract sub-components or hooks into separate files when clearly needed and without altering existing exports or behavior.
4. *Next.js 16 & Tailwind v4 Conventions:* Always `await` dynamic `params`, `searchParams`, `cookies()`, and `headers()`. Respect the existing `proxy.ts` / `middleware.ts` routing setup, and keep Tailwind v4 configuration CSS-first (`@theme`) rather than creating legacy `tailwind.config.*` files.
5. *i18n & Locale Sync:* Avoid hardcoding user-facing strings; use `next-intl` translation hooks/functions, keep all locale files in sync, and use localized navigation wrappers over raw `next/navigation` where configured.
6. *Supabase Safety:* Never modify database schemas, RLS policies, or shared `lib/supabase/*` clients without asking first. Always check generated database types (`types/supabase.ts`) before writing queries.
7. *Vitest & Mock Isolation:* Write unit tests for new business logic and utilities using Vitest; mock Supabase clients and external services so tests never hit live networks.
8. *Verification Required:* After every code change, run `npx tsc --noEmit && npm run test && npm run lint && npm run build` to verify types, Vitest unit tests, linting, and the production build before finishing.
