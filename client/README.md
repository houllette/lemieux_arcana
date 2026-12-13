# Lemieux Arcana Client

Add automatic handbook lookup to a package-aware lmx. This client uses
a [Lemieux Arcana](../README.md) server already running over the session's
MCP connection. Only the server needs Arcana, PostgreSQL or credentials.

## Grant access

First set up the server and test its two tools using the
[server walkthrough](../README.md#try-it-with-lmx). Keep the server under
`mcp_servers.handbook` in your personal config. Use an absolute executable
path and an environment reference for the database URL. Project servers
and servers selected by an extra MCP config file are ineligible.

Copy the `handbook` definition inside `mcpServers` from the walkthrough
into `mcp_servers.handbook` in `~/.lmx/config.json`. Keep the literal
environment reference. Start lmx without `--mcp-config` so the personal
definition wins. Add the following entries, merging with your existing
permissions and settings. These two allow rules apply to manual tool
calls too. Only grant them to a trusted server you control.

```json
{
  "permissions": {
    "mode": "ask",
    "allow": ["mcp__handbook__knowledge_search", "mcp__handbook__knowledge_fetch"]
  },
  "extension_options": {
    "lemieux_arcana_client": {
      "automatic": true,
      "server": "handbook",
      "epoch": "staff-v1",
      "max_results": 2,
      "max_bytes": 8192,
      "timeout_ms": 2500
    }
  }
}
```

This explicitly allows the original user task to reach the selected server
and cited evidence to reach your model. The server may use the encoder you
selected. Change the epoch with the user, collection, access rules or index.
The client never selects the tenant, database, model or command. Both
tools must be available, and tool policy must allow each call unchanged.
A missing server, denied call, stale passage or timeout withholds evidence.
The existing MCP tools remain available according to your tool policy.

## Install the local package

From this directory with the repository's toolchain, run

```sh
mix deps.get --check-locked
mix test
MIX_ENV=prod mix bundle
MIX_ENV=prod mix hex.build
lmx extension add lemieux_arcana_client@0.1.0 --archive lemieux_arcana_client-0.1.0.tar
lmx extension doctor
```

Reopen lmx. Ask about a unique phrase from an ingested document. Use
`lmx extension remove lemieux_arcana_client` to disable automatic lookup,
or `--no-user-extensions` for one session. Remove the MCP server separately
to stop offering the tools.

The client builds with Lemieux 1.4.0. Activation requires a newer runtime
with the knowledge API. On 1.4.0, continue using the MCP tools directly.
The [integration test](../test/automatic_client_test.exs) uses a real
PostgreSQL database, packaged server and scripted provider. No model key
is needed. The server binds a single authorized collection. Each result
uses an exact remote revision and a second digest over the received
passage. Keys longer than 192 bytes are ineligible for automatic lookup.
