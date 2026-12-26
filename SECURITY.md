# Security Policy

Northwake is a macOS VPN client. It runs a privileged launchd helper for TUN mode
and launches the bundled Veil Core executable.

## Supported versions

Only the latest published release gets security fixes; there are no
long-term-support branches.

| Version | Supported |
| ------- | --------- |
| Latest release | yes |
| older releases | no — update first |

## Reporting a vulnerability

Use GitHub's private vulnerability reporting, which opens a draft advisory
only the maintainers can see:

<https://github.com/eg5or/northwake-macos/security/advisories/new>

Please do not open a public issue for a security problem, and do not include
real subscription URLs, tokens, HWIDs or server addresses — the path of a
subscription URL *is* the access token. Replace them with placeholders.

What helps:

- the Northwake version (Settings → About) and the macOS version;
- whether the connection used System Proxy or TUN mode;
- the steps that reproduce the problem and what you expected instead;
- matching log lines from Console, filtered by `io.github.eg5or.northwake.mac` or
  `io.github.eg5or.northwake.mac.helper`, with any address or token removed.

## Scope

In scope: the app, its privileged helper and installer, the local control and
MCP socket, the update flow, and the bundled core as shipped.

Out of scope: vulnerabilities in the upstream projects themselves — report
those to the relevant upstream maintainers — and anything that already requires
the user's account, their admin password, or root.

## What Northwake already does

- No third-party Swift dependencies.
- The default build downloads a pinned Veil Core release and verifies the
  architecture-specific binary against the release SHA-256 manifest.
- A downloaded update is checked against the SHA-256 GitHub publishes for the
  release asset before it is unpacked. This does not replace signing, which
  needs a paid Apple Developer membership the project does not have.
- The local control API is a `0600` Unix socket that accepts same-uid peers
  only. MCP mode uses no TCP port and no token.
- The helper validates every configuration it runs: a size cap, an allowlist
  of sections, no filesystem paths, and loopback-only controllers.
- Automatic update checks start disabled. When enabled they go to this project's GitHub Releases endpoint.
- Optional TUN verification sends HTTPS requests to Apple and Cloudflare. See the [README](README.md) for details.
