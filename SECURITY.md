# Security policy

## Supported versions

| Version | Supported |
|---|---|
| 1.x | Yes |
| 1.0.0 release candidates | No, use 1.0.0 |
| Anything older (the `Experimental/` code in Swift-MCP-SDK) | No |

## Reporting a vulnerability

Please do not open a public issue for a security problem. Report it privately
through GitHub: **Security → Report a vulnerability** on this repository
(private vulnerability reporting). Include the version or commit, the platform,
steps to reproduce and what an attacker gains.

You get an answer within 7 days. Fixes are released as a patch version and
noted in [CHANGELOG.md](CHANGELOG.md) and a GitHub security advisory.

## Scope notes

- A mount exposes what the connected MCP server returns. Swift-MCPFS does not
  make an untrusted server trustworthy; tool execution is off unless the host
  allows each tool by name.
- `MCPFilesystemMountBroker` runs the system's setuid `fusermount3`; it never
  needs root itself and refuses to run as root. Problems in `fusermount3` or
  the kernel FUSE driver belong to those projects.
- Problems in the official Swift MCP SDK or in swift-mcp-extensions belong to
  those repositories; report them there.
