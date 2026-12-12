# Swift MCP SDK

[Swift Library](https://github.com/swift-library) maintains this fork of
[modelcontextprotocol/swift-sdk](https://github.com/modelcontextprotocol/swift-sdk).
This line is based on [1.0.0-rc.1](https://github.com/modelcontextprotocol/swift-sdk/tree/618f4cbe3b07e946ac5af8a4997b72b892725a35).
The upstream license and notices remain in [LICENSE](LICENSE).

## Compatibility guarantees

- On Windows, stdio uses owned duplicates of native pipe handles. Reads assemble
  bounded frames, writes are serialized, and disconnect waits for outstanding
  native operations. The caller retains the original handles. See the
  [Windows integration tests](Tests/WindowsIntegration/README.md).
- JSON integers in `MCP.Value` must fit in the platform's signed `Int`.
  Decoding rejects an integral floating-point fallback that may have lost
  precision. Encoding rejects integral doubles outside that range. Finite
  fractions retain their floating-point representation.
- Errors on a readable JSON-RPC request preserve its string or numeric ID.
  A malformed payload on a notification or a response to an outstanding
  request must not cause another reply. HTTP initialization validates the
  request before exposing a session.
- Stateful Streamable HTTP supports single JSON responses as well as the default
  SSE streams. Configure `sessionPrincipal:` with the verified caller's identity
  to bind a session to that caller in either mode. Each JSON reply belongs to
  one pending POST, even when a client reuses an ID after cancellation. See the
  [protocol guide](docs/protocol.md).

The upstream SDK handles protocol negotiation, experimental capabilities,
POSIX framing and HTTP event streams. Host applications own tool authorization.

## Dependency and maintenance

The package identity is `swift-mcp-sdk`. The library product and module are
both `MCP`. Pin an unreleased checkout by its full revision. Before publishing
a versioned Swift package, switch to a versioned dependency and refresh the
package lock.

The historical `0.13.x-computer-mcp.N` tags refer to the compatibility line
based on upstream 0.12.1. Published tags are immutable. When updating the base,
run the regression tests against upstream first and retain only changes that
are still needed. Run `swift build`, `swift test`, native Windows validation
and a downstream client and server before declaring platform support.
