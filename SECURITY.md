# Security

Run only trusted simulator builds on a Mac you control. appsim adapts a copy and executes native code on your host. Use temporary data and test accounts. Avoid real credentials. Network access is enabled unless you request offline mode.

Treat the owner credential, grants, operation receipts, accessibility output, images and logs as sensitive. An observer can see app content. Keep the state directory private and give each consumer only the access it needs.

## Report a vulnerability

Email contact@ailton.dev privately with the appsim revision, macOS and SDK versions, the affected boundary, expected impact and a minimal reproduction using synthetic data. Leave out secrets and proprietary binaries. Please keep the report out of public issues and pull requests.
