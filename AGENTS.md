# Working on Kitestring for Mac

- Read [the setup guide](docs/AGENTS.md) for installing skills and Mac Home. Ask which client to configure only when the current client and user preference are both unclear. Use `--dry-run` first and preserve unrelated entries.
- For local development, read [build and test instructions](docs/INSTALL.md). Never install a build on another computer, grant permissions or change login items as a side effect of a build.
- Test with disposable homes, sample sessions and mock peers. Keep the normal agent approval settings. Separate local checks from changes on a real phone or Mac.
- Review [privacy guidance](SECURITY.md). Do not commit local state, accounts, internal addresses, personal dictionaries, sign-in data or recordings. Use synthetic fixtures. Report failures without copying verbose logs, credentials or pairing links.
- Keep the signed distribution and local community build distinct. Update docs and tests alongside changes. Third-party licenses and contributor notices must be preserved.
