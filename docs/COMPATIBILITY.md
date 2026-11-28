# Compatibility policy

This is what agents and other clients of UseMac can rely on from one release to the next. It covers the Unix
socket (NDJSON), the MCP server and the `usemac` CLI. The Chrome extension bridge between the app and its bundled
extension has its own version ([BRIDGE-PROTOCOL.md](BRIDGE-PROTOCOL.md)) and is not covered here.

Until 1.0 ships, this is the intended policy, and the [changelog](../CHANGELOG.md)'s pre-1.0 caveat still applies.

## Protocol version and capabilities

The `status` socket result and `usemac status --json` carry two fields:

- `protocolVersion`: an integer that changes only with a breaking change. The current `protocolVersion` is `1`.
- `capabilities`: the names of the socket methods the daemon answers, sorted.

The text outputs, `usemac status` and the MCP status (`usemac_discover` with `kind: "status"`, or
`usemac_session` with `action: "status"`), show only the version and the number of methods, for example
`Protocol: 1 | <count> socket methods`. Read the list from the socket result or `--json`.

A daemon released before protocol versions (0.11.0 and earlier) sends neither field. Treat it as older than
protocol `1`. When the CLI's own protocol version differs from the daemon's, `usemac status` prints one line that
says which side is older (on stderr with `--json`, so stdout stays valid JSON).

## Stable within a major version

- Socket method names.
- Parameter and result field names.
- Error codes (`error.code`).
- CLI exit codes (the "Exit codes" table in `usemac --help` and `.agents/AGENTS.md`).
- MCP tool names, including the legacy names below.

## Additive changes

Minor versions may add new optional fields and new methods. They keep `protocolVersion`.

- Clients must ignore fields they don't know.
- Check `capabilities` before using a newer method. An older daemon doesn't list it and can't answer it.

## Breaking changes

Removing or renaming a method, a field, an error code, a CLI exit code or an MCP tool, or changing what one of them
means, is a breaking change. It bumps `protocolVersion` and the major version. A deprecation is announced in the
changelog at least one minor release before the removal.

## Legacy MCP tool names

`tools/call` still accepts these names from before the tools were consolidated. `tools/list` doesn't list them.
They are accepted throughout 1.x and removed no earlier than 2.0:

- `usemac_status`
- `usemac_list_apps`
- `usemac_browser_tabs`
- `usemac_browser_observe`
- `usemac_browser_act`
- `usemac_browser_screenshot`
- `usemac_vision_status`
- `usemac_vision_query`
- `usemac_task_start`
- `usemac_task_complete`
- `usemac_highlight`
- `usemac_report_prepare`

A test pins this list (`ProtocolCompatibilityTests.legacyMCPToolAliases`), so adding or removing a name is a
deliberate change to the code, this list and the changelog.
