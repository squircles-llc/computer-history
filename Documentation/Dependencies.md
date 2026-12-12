# Dependencies

What the app depends on that other people make, and how a change upstream is noticed. `bom.json`, at the top of the repository, is the one list. Nothing here updates by itself: every means below ends in a pull request that a person reads.

## The bill of materials

`bom.json` is a [CycloneDX](https://cyclonedx.org) bill of materials in JSON, specification version 1.7. It has the name that CycloneDX gives such a file, so that tools find it without being told, and it is at the top because it describes the whole repository; the paths in it are from the top. It is written by hand and by the watch below, not made by a build, so it describes the sources (`metadata.lifecycles` says `pre-build`). It has no `serialNumber`, `version` or `metadata.timestamp`, which the specification leaves optional: they are for a document that a tool makes anew each time, and here git says which state of the file is which. The app is `metadata.component`. The rest are `components`, of four kinds.

- A manifest of packages: what the build takes by version through a file that Dependabot reads. The component is the thing whose versions the file fixes, with the file as an external reference of the type `build-meta` and the two properties `computer-history:dependabot:ecosystem` and `computer-history:dependabot:directory`, as `.github/dependabot.yml` names them. Dependabot watches them, weekly, and opens a pull request for a new version. They are the word index (`Packages/WordIndex/Cargo.toml` and `Cargo.lock`), the Rust toolchain (`Packages/WordIndex/rust-toolchain.toml`) and the workflows, whose actions are named by commit. The packages and actions themselves are not listed one by one: the lock file and the workflow files say which they are, Dependabot changes those files, and a second list here would be wrong after each of its pull requests. `compositions` says that this part is incomplete. What the build does not put in the app has the scope `excluded`.
- A Swift package that the project file takes by version: KeyboardShortcuts. The component has the version taken and a package URL at that release's tag, the project file and `Package.resolved` as external references of the type `build-meta`, and its licence as for copied sources, the text in `Scripts/Acknowledgments/PackageLicenses/` since the package is not in the repository. Dependabot does not read the packages of an Xcode project, so the watch below compares the version with the package's latest release.
- Source files copied into the repository from another project. The component names the folder here (`evidence.occurrences`), the licence (`licenses`) and each licence file that was read with its SHA-256 (an external reference of the type `license`; the build makes the app's notices from them: "Acknowledgments" in `Lessons.md`). Its `pedigree` has the project copied from as its ancestor, with the commit copied as the version and in the package URL, and a note that the files were changed. The one such component is the Cohere Transcribe pipeline from FluidAudio, in `Packages/FluidAudioCohere/`.
- A model the app runs, of the type `machine-learning-model`. The models are not in the repository (`isExternal`, and the scope `optional`: the app runs without them); they are converted to Core ML from the publisher's files, and the app downloads them from a release of this repository made for them (`Architecture.md`, "Installing a model"). The component is the converted model: what it does (`modelCard`) and the folder under `Models/` in the library that holds its files (the property `computer-history:model:folder`). Its `pedigree` has the publisher's model as its ancestor: the publisher, the repository (on Hugging Face or GitHub, as a package URL) and the revision the installed files were made from. Its licence (`licenses`) and the file with the licence's text, with its SHA-256 (an external reference of the type `license`), are recorded as for copied sources, and the app's notices name the model under that text; as the model is not in the repository, the text is in `Scripts/Acknowledgments/ModelLicenses/`. The models are:
- A tool taken as a release: `cyclonedx-cli`, which validates this file. The component has the release's tag as its version and in its package URL, the scope `excluded`, and the file for each platform as an external reference of the type `distribution` with its SHA-256.

| Model | Upstream |
| --- | --- |
| The text model, EmbeddingGemma 2 | `google/embeddinggemma-2` |
| The picture model, SigLIP 2 base, patch 16, 256 | `google/siglip2-base-patch16-256` |
| The finder of pictures, PP-DocLayoutV4 | `PaddlePaddle/PP-DocLayoutV4_safetensors` |
| The ranking model, Qwen3-Reranker 0.6B | `Qwen/Qwen3-Reranker-0.6B` |
| The transcription model with its word time heads, Cohere Transcribe 2 Nano | `FluidInference/cohere-transcribe-2.0-nano-coreml`, a conversion of `CohereLabs/cohere-transcribe-2.0-nano` (the ancestor's own ancestor) |
| The echo canceller, DTLN-aec 512 | `breizhn/DTLN-aec` on GitHub |

The echo canceller is under the MIT License, with its author's copyright line (`Scripts/Acknowledgments/ModelLicenses/DTLN-aec.txt`); the other models are under the Apache License 2.0 (`Scripts/Acknowledgments/ModelLicenses/Apache-2.0.txt`).

What the watch keeps is in the same file, as properties of the component it watches: the ancestor, or the tool. CycloneDX has no field for them, so they have names of this project's own, under `computer-history:watch:`.

| Property | What it holds |
| --- | --- |
| `path` | A path of the upstream repository. Only commits to these paths count. One property for each path. |
| `seen` | The newest commit, revision or release that the watch has seen. |
| `family` | A search among the publisher's models on Hugging Face, so that a new model of the same line is noticed. |
| `known` | A model that the search is known to find. One property for each model. |

Not in the bill of materials, because they are not fixed to a version: Xcode and the macOS SDK (the README gives the oldest that build the app), and the build's tools from Homebrew (`cargo-about`, `jq`).

## Validation

`Scripts/validate-bom.sh` validates the file against the JSON schema of its specification version with [cyclonedx-cli](https://github.com/CycloneDX/cyclonedx-cli), the CycloneDX project's own tool. The script holds no version of its own: it reads the release, the file for its platform and the file's checksum from the tool's component in `bom.json`, downloads the file, and uses it only when it has that checksum. `.github/workflows/bom.yml` runs the script for every push and pull request that changes the file, and the watch runs it on what it wrote. To run it on a Mac: `sh Scripts/validate-bom.sh bom.json /path/to/keep/the/tool`.

## The watch

`.github/workflows/dependencies.yml` runs `Scripts/dependencies.sh` once a week and when started by hand. The script asks public interfaces only (GitHub's and Hugging Face's) and needs no secret.

- For every component or ancestor with a package URL at a commit or revision, it reads the newest of the upstream repository; with `path` properties, the commits to those paths after the commit taken.
- For a package URL at a release's tag, it reads the latest release.
- For an ancestor with a `family`, it reads the publisher's models that match the search.
- It stops with an error when the file names a manifest that `.github/dependabot.yml` does not have, or when a version is not the one in its package URL.

Where an upstream has moved past what the file has seen, the script writes what it saw into the file: `seen` or a new `known`. The workflow then opens one pull request from the branch `dependency-watch`, or brings the open one up to date. The pull request changes only those properties, and its description lists what moved, with links. Merging it says that the changes were read, so they are not reported again; it brings nothing over. When nothing has moved, the workflow closes the pull request and deletes the branch. The report is a pull request because issues are off in this repository, and it changes the bill of materials, not a report file, so that `main` holds no report that goes stale.

The workflow needs the repository setting "Allow GitHub Actions to create and approve pull requests" (Settings, Actions, General).

## Bringing a change over

- A package: read and merge Dependabot's pull request.
- A Swift package: raise the version in the project file, resolve it (`xcodebuild -resolvePackageDependencies`), read the package's licence again (its checksum in `bom.json`), and write the new version into the component's `version` and `purl` (remove `seen`).
- Copied sources: compare the upstream's files at the commit copied with its files at the new commit, apply the difference to the folder here, and write the new commit into the ancestor's `version` and `purl` in `bom.json` (remove `seen`) and into the line at the top of each copied file. The folder's `README.md` says what this repository changed in the files.
- The validator: write the new release's tag into the component's `version` and `purl`, and the new files' addresses and SHA-256 into its `distribution` references (remove `seen`). The validation workflow then runs with it.
- A model: convert the new files, install them, write the revision they were made from into the ancestor's `version` and `purl` (remove `seen`), publish the models in a new release, and write its address and the archives' sizes and digests into `ModelRelease`.

## Adding a dependency

A change that adds a dependency adds its component to `bom.json` in the same change, in the shape of its kind above: a manifest (and its entry in `.github/dependabot.yml`), a copied source with its folder, commit, watched paths and licence files, a model with its upstream and revision, or a tool with its release and checksums. A change that removes one removes its component. Keep the file as `jq --indent 2 .` writes it, which is how the watch writes it, so that its pull request shows only what it changed.
