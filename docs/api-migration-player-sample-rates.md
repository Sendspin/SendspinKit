# Player sample-rate support

`PlayerConfiguration.minimumSupportedSampleRate` is 1334 Hz. Every format in `supportedFormats`, including fallback formats, must meet this minimum under all output sample-rate policies. Configuration construction throws the existing `ConfigurationError.invalidSampleRate` for lower rates; remove those formats or replace them with supported rates before constructing the player configuration.

Both public `setPlayerFormatPreference` overloads reject explicit lower rates before changing preferences or publishing `client/state`. Preferences and automatic output-route requests still select from the effective advertised catalog; a device snapshot does not add a format. Active player `stream/start` messages below the minimum follow the existing invalid-format error path without starting the engine. Inactive role objects retain their existing ignore behavior. General `AudioFormatSpec` construction and wire decoding retain their positive-rate range; a valid wire format is not necessarily a supported player format.

The minimum is derived as `ceil(1 / (0.005 * 0.150))`: a whole-frame drop or insertion must fit the ±0.5% correction budget in each sliding 150 ms window. Below 1334 Hz even one frame exceeds that budget. At the minimum, a source frame lasts about 0.750 ms, below the ±1 ms floor, but corrections are coarse. This admissibility boundary is not proof of convergence, native-device accuracy, or the ±0.5 ms SHOULD target at every admitted rate. The rendered recovery matrices demonstrate 24/32/44.1/48/96/192 kHz; calibrated output accuracy and acoustic behavior remain separate hardware gates.

No new error enum case or exhaustive-switch migration is required. Higher-rate defaults and advertised format ordering are unchanged.
