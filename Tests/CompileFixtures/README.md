# Transport receive metadata compile contract

After `swift test` builds the library, typecheck `TransportMetadata.swift` against the built module. The default mode must compile. With `-D TRANSPORT_METADATA_MISSING`, both constructions must fail specifically for missing `receivedAt`.

For the Xcode SwiftPM build layout on Apple Silicon:

```sh
set -o pipefail
args=(-I .build/debug -F .build/debug
  -Xcc -fmodule-map-file=.build/out/Intermediates.noindex/GeneratedModuleMaps/CElligator.modulemap
  -Xcc -fmodule-map-file=.build/debug/include/module.modulemap)
timeout 30 xcrun swiftc -typecheck "${args[@]}" Tests/CompileFixtures/TransportMetadata.swift
timeout 30 xcrun swiftc -typecheck -D TRANSPORT_METADATA_MISSING "${args[@]}" Tests/CompileFixtures/TransportMetadata.swift
```

The second command intentionally exits nonzero. Other build layouts require the corresponding built module, framework and C module-map paths.

Custom transports must construct `.text(value, receivedAt: stamp)` and `.binary(data, receivedAt: stamp)`, capturing `stamp = PresentationInstant.now` in the WebSocket delivery callback before queueing or task/actor hops. Preserve that value until consumption. It is monotonic presentation-domain time, not a fresh wall-clock reading. Exhaustive frame switches must unpack or explicitly ignore the second associated value. There is no untimed compatibility case.
