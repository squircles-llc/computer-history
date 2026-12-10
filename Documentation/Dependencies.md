# Dependencies

What the app depends on that other people make, and how a change upstream is noticed. `Dependencies.json`, at the top of the repository, is the one list. Nothing here updates by itself: every means below ends in a pull request that a person reads.

## The inventory

`Dependencies.json` has three lists.

- `packages`: what the build takes by version through a manifest. Each entry names the ecosystem and the folder of the manifest, as `.github/dependabot.yml` does. Dependabot watches them, weekly, and opens a pull request for a new version. They are the Rust packages of the word index (`Packages/WordIndex/Cargo.toml`), the Rust toolchain (`Packages/WordIndex/rust-toolchain.toml`) and the actions the workflows use, which are named by commit. The app has no Swift package.
- `copied`: source files copied into the repository from another project. Each entry names the folder here, the project's repository on GitHub, the commit copied, the paths copied from, and the licence files that were read (the build makes the app's notices from them: "Acknowledgments" in `Lessons.md`). The one entry is the Cohere Transcribe pipeline from FluidAudio, in `Packages/FluidAudioCohere/`.
- `models`: the models the app runs. They are not in the repository and the app does not download them; they are converted to Core ML from the publisher's files. Each entry names the folder under `Models/` in the library that holds the converted files, the publisher's repository (on Hugging Face or GitHub) and the revision the installed files were made from. The models are: `family` names a search among the publisher's models, with the models already known, so that a new model of the same line is noticed.

| Model | Upstream |
| --- | --- |
| The text model, EmbeddingGemma 2 | `google/embeddinggemma-2` |
| The picture model, SigLIP 2 base, patch 16, 256 | `google/siglip2-base-patch16-256` |
| The finder of pictures, PP-DocLayoutV4 | `PaddlePaddle/PP-DocLayoutV4_safetensors` |
| The transcription model with its word time heads, Cohere Transcribe 2 Nano | `FluidInference/cohere-transcribe-2.0-nano-coreml`, a conversion of `CohereLabs/cohere-transcribe-2.0-nano` |
| The echo canceller, DTLN-aec 512 | `breizhn/DTLN-aec` on GitHub |

Not in the inventory, because they are not fixed to a version: Xcode and the macOS SDK (the README gives the oldest that build the app), and the build's tools from Homebrew (`cargo-about`, `jq`).

## The watch

`.github/workflows/dependencies.yml` runs `Scripts/dependencies.sh` once a week and when started by hand. The script asks public interfaces only (GitHub's and Hugging Face's) and needs no secret.

- For copied sources it lists the commits to the copied paths after the commit copied.
- For a model it reads the newest revision of the upstream repository, and the publisher's models that match the family's search.
- It stops with an error when `Dependencies.json` lists a package entry that `.github/dependabot.yml` does not have.

Where an upstream has moved past what the inventory has seen, the script writes what it saw into the inventory: `seen` (the newest commit or revision) or a new name in the family's `known`. The workflow then opens one pull request from the branch `dependency-watch`, or brings the open one up to date. The pull request changes only those fields, and its description lists what moved, with links. Merging it says that the changes were read, so they are not reported again; it brings nothing over. When nothing has moved, the workflow closes the pull request and deletes the branch. The report is a pull request because issues are off in this repository, and it changes the inventory, not a report file, so that `main` holds no report that goes stale.

The workflow needs the repository setting "Allow GitHub Actions to create and approve pull requests" (Settings, Actions, General).

## Bringing a change over

- A package: read and merge Dependabot's pull request.
- Copied sources: compare the upstream's files at the commit copied with its files at the new commit, apply the difference to the folder here, and write the new commit into `commit` in `Dependencies.json` (remove `seen`) and into the line at the top of each copied file. The folder's `README.md` says what this repository changed in the files.
- A model: convert the new files, install them, and write the revision they were made from into `revision` (remove `seen`).

## Adding a dependency

A change that adds a dependency adds its line to `Dependencies.json` in the same change: a package entry (and its entry in `.github/dependabot.yml`), a copied source with its folder, commit, paths and licence files, or a model with its upstream and revision. A change that removes one removes its line.
