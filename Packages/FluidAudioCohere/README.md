# The Cohere Transcribe pipeline, from FluidAudio

The files in this folder and in `Sources` under it are not under the licence of the rest of this repository. They come from [FluidAudio](https://github.com/FluidInference/FluidAudio) and are under the Apache License 2.0, whose text is in `LICENSE` here. FluidAudio has no `NOTICE` file.

- The FluidAudio commit the files were copied from is in `bom.json`, at the top of the repository: the version of the ancestor of the component `FluidAudioCohere`. A workflow reads it to tell when FluidAudio has changed its Cohere files since.
- In `Sources`, `CohereAsrConfig.swift`, `CoherePipeline.swift` and `CohereWordAligner.swift` are FluidAudio's `Sources/FluidAudio/ASR/Cohere/`. `Float16Conversion.swift` is its `Sources/FluidAudio/Shared/Float16Conversion.swift`.
- `CohereSupport.swift` holds the parts of FluidAudio's `ModelNames.swift` and `ASR/Parakeet/AsrTypes.swift` that those files use, and a logger in place of FluidAudio's `AppLogger`.

Each file says at its top what was changed in it. The changes are kept few, and the code is not restyled, so that the files can be compared with FluidAudio's:

- The types are marked `nonisolated`, because this app's declarations are isolated to the main actor unless they say otherwise, and one protocol type is written with `any`.
- The models' download source is left out: the app downloads its models from its own source.
- The word aligner turns the word time head's numbers into probabilities in place. This is FluidAudio's own later change, commit 824225fe4c90b9713e8fee0652dbd38b29f1499f, brought over on its own.
- The decode loop gives each token's log-probability and the probability of the no-speech token, and can draw tokens at a temperature from a seeded generator. The app's `DecodingFallback` decides with them when a window is decoded again.

How a change of FluidAudio's is noticed and brought over is in `Documentation/Dependencies.md`.
