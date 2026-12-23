# Security Policy

## Supported versions

Only the latest version on `main` receives security fixes.

## Report a vulnerability

Do not open a public issue. Send a [private report](https://github.com/6c696e68/Lumoff/security/advisories/new) on GitHub with:

- what the problem is and what an attacker could do
- the steps to reproduce it
- the Lumoff commit and the macOS version

## What to know about Lumoff

- It is not sandboxed and uses private CoreGraphics APIs to turn displays off.
- Any app or website that can open a `lumoff://` URL can ask Lumoff to turn displays off or on. macOS or the browser may ask for confirmation first.
