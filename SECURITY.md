# Security and responsible reporting

Sonata 1.6.2 is experimental. It includes a system-wide Core Audio plug-in and a local HTTP audio server. Use a trusted private network. Do not expose the server to the internet. Keep macOS protections enabled. A checksum helps detect a changed download but cannot authenticate a compromised release channel.

For a suspected vulnerability, use **Security → Report a vulnerability** on the GitHub repository if available. See [GitHub’s private reporting instructions](https://docs.github.com/en/code-security/security-advisories/guidance-on-reporting-and-writing-information-about-vulnerabilities/privately-reporting-a-security-vulnerability). If private reporting is unavailable, open a public issue asking for a private contact method without disclosing the vulnerability.

Include the Sonata version, macOS version, impact and minimal reproduction steps in the private report. Use synthetic audio if an example is necessary. Never share Keychain credentials, stream URLs, unredacted logs, device identifiers, private audio or recovery files. No response deadline or security audit is promised.
