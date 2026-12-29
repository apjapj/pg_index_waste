#!/usr/bin/env bash
# check-docs.sh: database-free regression checks for the 2026-11-16 close-out fixes.
set -euo pipefail
cd "$(dirname "$0")/.."
fail=0
bad() { printf '  FAIL  %s\n' "$1"; fail=1; }
ok()  { printf '  ok    %s\n' "$1"; }

if ! grep -qi 'skeleton' INSTALL.md; then
    ok "INSTALL.md is not the skeleton text"
else
    bad "INSTALL.md still says skeleton"
fi
if grep -q 'index_waste_bloat(oid)' INSTALL.md \
   && grep -q 'index_waste_command(interval, boolean)' INSTALL.md \
   && grep -q 'index_waste_command(oid)' INSTALL.md \
   && ! grep -qi 'no Act command' INSTALL.md; then
    ok "INSTALL.md names the Stage 3 readers and the Stage 4 command"
else
    bad "INSTALL.md does not describe the actual readers and command"
fi
if grep -q '^## 0.2.0 - ' CHANGELOG.md && grep -q '^## 0.1.0 - ' CHANGELOG.md \
   && grep -q 'Status: \*\*0.2.0' README.md; then
    ok "README and CHANGELOG name 0.2.0"
else
    bad "README and CHANGELOG do not name 0.2.0"
fi
if grep -q 'index_waste_sample(timestamptz)' INSTALL.md \
   && grep -q 'index_waste_notify(interval)' INSTALL.md \
   && grep -q 'index_waste_notify_resolved()' INSTALL.md; then
    ok "INSTALL.md names the 0.2.0 sampler and alert functions"
else
    bad "INSTALL.md does not describe the 0.2.0 sampler and alerts"
fi
if grep -q 'maintainer = "Piotr Adamiak <maintainer@slonik.vip>"' pgxn.toml \
   && ! grep -q 'placeholder@example.invalid' pgxn.toml; then
    ok "pgxn.toml has the approved public maintainer"
else
    bad "pgxn.toml does not have the approved public maintainer"
fi
if grep -q 'does not return a `waste_classes` array' docs/design.md \
   && grep -q 'separate `constraint_owned`' docs/design.md \
   && grep -q 'does not return a separate' docs/design.md; then
    ok "the design matches the shipped output shape"
else
    bad "the design still promises output fields the code does not return"
fi
if grep -RIn '19rc1\|19rc2\|19 RC' README.md docs/design.md .forgejo/workflows >/dev/null 2>&1; then
    bad "stale 19rc1, 19rc2 or 19 RC text remains"
else
    ok "19.0 wording is used"
fi
if [ "$fail" -eq 0 ]; then echo "docs checks passed"; else echo "docs checks failed"; fi
exit "$fail"
